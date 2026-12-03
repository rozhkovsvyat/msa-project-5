package com.example.batchprocessing;

import javax.sql.DataSource;

import org.springframework.batch.core.Job;
import org.springframework.batch.core.Step;
import org.springframework.batch.core.configuration.annotation.StepScope;
import org.springframework.batch.core.job.DefaultJobParametersValidator;
import org.springframework.batch.core.job.builder.JobBuilder;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.batch.core.step.builder.StepBuilder;
import org.springframework.batch.item.database.JdbcBatchItemWriter;
import org.springframework.batch.item.database.builder.JdbcBatchItemWriterBuilder;
import org.springframework.batch.item.file.FlatFileItemReader;
import org.springframework.batch.item.file.FlatFileParseException;
import org.springframework.batch.item.file.builder.FlatFileItemReaderBuilder;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.io.ResourceLoader;
import org.springframework.dao.TransientDataAccessException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.jdbc.support.SQLErrorCodeSQLExceptionTranslator;
import org.springframework.jdbc.datasource.DataSourceTransactionManager;
import org.springframework.retry.backoff.ExponentialBackOffPolicy;

/**
 * Задание importProductJob: один шаг ETL «CSV-отчёт склада → проверка и данные лояльности → products».
 */
@Configuration
public class BatchConfiguration {

	public static final String INPUT_FILE = "inputFile";

	/** Extract: строки отчёта склада. Ресурс — из параметра задания (file:, classpath:). */
	@Bean
	@StepScope
	public FlatFileItemReader<Product> reader(@Value("#{jobParameters['inputFile']}") String inputFile,
			ResourceLoader resourceLoader) {
		return new FlatFileItemReaderBuilder<Product>()
			.name("productItemReader") // под этим именем позиция чтения хранится в JobRepository
			.resource(resourceLoader.getResource(inputFile))
			.delimited()
			.names("productId", "productSku", "productName", "productAmount", "productData")
			.targetType(Product.class)
			.build();
	}

	@Bean
	public LoyalityLookup loyalityLookup(JdbcTemplate jdbcTemplate) {
		return new JdbcLoyalityLookup(jdbcTemplate);
	}

	/** Transform: проверка строки и обновление признака лояльности из таблицы loyality_data. */
	@Bean
	@StepScope
	public ProductItemProcessor processor(LoyalityLookup loyalityLookup) {
		return new ProductItemProcessor(loyalityLookup);
	}

	/** Load: upsert по productId — повторная загрузка того же товара обновляет строку, а не падает на ключе. */
	@Bean
	public JdbcBatchItemWriter<Product> writer(DataSource dataSource) {
		// Перевод ошибок по кодам PostgreSQL: 55P03 (lock timeout) внутри пакетной вставки становится
		// CannotAcquireLockException, то есть временной ошибкой для retry. Переводчик по умолчанию
		// в Spring 6 оставляет её UncategorizedSQLException, и повтора не будет.
		JdbcTemplate jdbcTemplate = new JdbcTemplate(dataSource);
		jdbcTemplate.setExceptionTranslator(new SQLErrorCodeSQLExceptionTranslator(dataSource));
		return new JdbcBatchItemWriterBuilder<Product>()
			.namedParametersJdbcTemplate(new NamedParameterJdbcTemplate(jdbcTemplate))
			.sql("""
					INSERT INTO products (productId, productSku, productName, productAmount, productData)
					VALUES (:productId, :productSku, :productName, :productAmount, :productData)
					ON CONFLICT (productId) DO UPDATE SET
					    productSku = EXCLUDED.productSku,
					    productName = EXCLUDED.productName,
					    productAmount = EXCLUDED.productAmount,
					    productData = EXCLUDED.productData""")
			.itemSqlParameterSourceProvider(product -> new MapSqlParameterSource()
				.addValue("productId", product.productId())
				.addValue("productSku", product.productSku())
				.addValue("productName", product.productName())
				.addValue("productAmount", product.productAmount())
				.addValue("productData", product.productData()))
			.build();
	}

	@Bean
	@StepScope
	public ProductSkipListener skipListener(JdbcTemplate jdbcTemplate,
			@Value("#{jobParameters['inputFile']}") String inputFile) {
		return new ProductSkipListener(jdbcTemplate, inputFile);
	}

	@Bean
	public Job importProductJob(JobRepository jobRepository, Step step1, JobCompletionNotificationListener listener) {
		return new JobBuilder("importProductJob", jobRepository)
			.validator(new DefaultJobParametersValidator(new String[] { INPUT_FILE }, new String[0]))
			.listener(listener)
			.start(step1)
			.build();
	}

	@Bean
	public Step step1(JobRepository jobRepository, DataSourceTransactionManager transactionManager,
			FlatFileItemReader<Product> reader, ProductItemProcessor processor, JdbcBatchItemWriter<Product> writer,
			ProductSkipListener skipListener, ImportProperties props) {
		ExponentialBackOffPolicy backOff = new ExponentialBackOffPolicy();
		backOff.setInitialInterval(1_000);
		backOff.setMultiplier(2.0);
		backOff.setMaxInterval(10_000);

		return new StepBuilder("step1", jobRepository)
			.<Product, Product>chunk(props.chunkSize(), transactionManager)
			.reader(reader)
			.processor(processor)
			.writer(writer)
			.faultTolerant()
			// Ошибки данных: строку пропускаем и записываем в products_rejected, пока их не больше лимита.
			.skip(FlatFileParseException.class)
			.skip(InvalidProductException.class)
			.skipLimit(props.skipLimit())
			// Временные ошибки БД (блокировка, обрыв соединения): повторяем чанк с паузой.
			.retry(TransientDataAccessException.class)
			.retryLimit(props.retryLimit())
			.backOffPolicy(backOff)
			// Результат проверки и поиска лояльности не пересчитывается при повторе записи чанка.
			.processorNonTransactional()
			.listener(new RetryLoggingListener())
			.listener(skipListener)
			.build();
	}

}
