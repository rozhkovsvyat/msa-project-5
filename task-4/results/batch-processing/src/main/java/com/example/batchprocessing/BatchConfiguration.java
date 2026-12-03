package com.example.batchprocessing;

import javax.sql.DataSource;

import org.springframework.batch.core.ItemReadListener;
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
import org.springframework.batch.item.file.builder.FlatFileItemReaderBuilder;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.io.ResourceLoader;
import org.springframework.dao.TransientDataAccessException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.jdbc.datasource.DataSourceTransactionManager;
import org.springframework.jdbc.support.SQLErrorCodeSQLExceptionTranslator;
import org.springframework.retry.backoff.NoBackOffPolicy;

/**
 * Задание importProductJob: один шаг ETL «CSV-отчёт склада → проверка и данные лояльности → products».
 * Экземпляр задания определяют два параметра: путь к файлу и версия его содержимого.
 */
@Configuration
public class BatchConfiguration {

	public static final String JOB_NAME = "importProductJob";

	public static final String INPUT_FILE = "inputFile";

	public static final String FILE_VERSION = "fileVersion";

	/** Extract: строки отчёта склада с номером и исходным текстом. Ресурс — из параметра задания. */
	@Bean
	@StepScope
	public FlatFileItemReader<ReportLine> reader(@Value("#{jobParameters['inputFile']}") String inputFile,
			ResourceLoader resourceLoader) {
		return new FlatFileItemReaderBuilder<ReportLine>()
			.name("productItemReader") // под этим именем позиция чтения хранится в JobRepository
			.resource(resourceLoader.getResource(inputFile))
			.lineMapper(new ReportLineMapper())
			.build();
	}

	@Bean
	public LoyalityLookup loyalityLookup(JdbcTemplate jdbcTemplate) {
		return new JdbcLoyalityLookup(jdbcTemplate);
	}

	/** Transform: проверка строки и признак лояльности из таблицы loyality_data. */
	@Bean
	@StepScope
	public ProductItemProcessor processor(LoyalityLookup loyalityLookup) {
		return new ProductItemProcessor(loyalityLookup);
	}

	/** Load: upsert по productId. Повторная загрузка того же товара обновляет строку. */
	@Bean
	public JdbcBatchItemWriter<Product> writer(DataSource dataSource) {
		// Переводчик по кодам PostgreSQL: 55P03 (lock_timeout) и 40P01 (deadlock) внутри пакетной вставки
		// становятся CannotAcquireLockException и PessimisticLockingFailureException, то есть временными ошибками.
		// Переводчик JdbcTemplate по умолчанию в Spring 6 оставляет их UncategorizedSQLException (см. тест ExceptionTranslationTest).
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
	public RejectedLineRecorder rejectedLineRecorder(JdbcTemplate jdbcTemplate,
			DataSourceTransactionManager transactionManager,
			@Value("#{jobParameters['inputFile']}") String inputFile,
			@Value("#{jobParameters['fileVersion']}") String fileVersion,
			@Value("#{stepExecution.jobExecutionId}") Long jobExecutionId) {
		return new RejectedLineRecorder(jdbcTemplate, transactionManager, inputFile, fileVersion, jobExecutionId);
	}

	@Bean
	@StepScope
	public RejectedLinesSkipPolicy rejectedLinesSkipPolicy(JdbcTemplate jdbcTemplate, ImportProperties props,
			@Value("#{jobParameters['inputFile']}") String inputFile,
			@Value("#{jobParameters['fileVersion']}") String fileVersion) {
		return new RejectedLinesSkipPolicy(jdbcTemplate, inputFile, fileVersion, props.skipLimit());
	}

	@Bean
	@StepScope
	public RetryPauseListener retryPauseListener(ImportProperties props) {
		return new RetryPauseListener(props.retryPause());
	}

	@Bean
	public Job importProductJob(JobRepository jobRepository, Step step1, JobCompletionNotificationListener listener,
			RunningJobs runningJobs) {
		return new JobBuilder(JOB_NAME, jobRepository)
			.validator(new DefaultJobParametersValidator(new String[] { INPUT_FILE, FILE_VERSION }, new String[0]))
			.listener(runningJobs)
			.listener(listener)
			.start(step1)
			.build();
	}

	@Bean
	public Step step1(JobRepository jobRepository, DataSourceTransactionManager transactionManager,
			FlatFileItemReader<ReportLine> reader, ProductItemProcessor processor, JdbcBatchItemWriter<Product> writer,
			RejectedLineRecorder rejectedLineRecorder, RejectedLinesSkipPolicy rejectedLinesSkipPolicy,
			RetryPauseListener retryPauseListener, ImportProperties props) {
		return new StepBuilder("step1", jobRepository)
			.<ReportLine, Product>chunk(props.chunkSize(), transactionManager)
			.reader(reader)
			.processor(processor)
			.writer(writer)
			.faultTolerant()
			// Ошибки данных: строка уходит в products_rejected, загрузка идёт дальше, пока ошибок
			// в этой версии файла не больше лимита. Ошибка проверки не откатывает чанк.
			.skipPolicy(rejectedLinesSkipPolicy)
			.noRollback(InvalidProductException.class)
			// Временные ошибки БД (ожидание блокировки, deadlock): чанк откатывается и выполняется заново.
			// Паузы между попытками нет внутри транзакции: её делает RetryPauseListener после отката.
			.retry(TransientDataAccessException.class)
			.retryLimit(props.retryLimit())
			.backOffPolicy(new NoBackOffPolicy())
			// Результат проверки и поиска лояльности не пересчитывается при повторе записи чанка.
			.processorNonTransactional()
			.listener(new RetryLoggingListener())
			.listener(retryPauseListener)
			// Один объект слушает и ошибки чтения, и ошибки обработки: Spring Batch регистрирует его по обоим интерфейсам.
			.listener((ItemReadListener<ReportLine>) rejectedLineRecorder)
			.build();
	}

}
