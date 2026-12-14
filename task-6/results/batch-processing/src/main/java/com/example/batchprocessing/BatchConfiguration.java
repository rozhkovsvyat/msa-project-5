package com.example.batchprocessing;

import javax.sql.DataSource;

import io.micrometer.core.instrument.config.MeterFilter;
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
import org.springframework.batch.support.transaction.ResourcelessTransactionManager;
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
 * Задание importProductJob — ETL «CSV-отчёт склада → проверка и данные лояльности → остатки» в два шага:
 * <ol>
 * <li>loadStep — чанками читает файл, проверяет строки, добавляет признак лояльности и пишет в products_staging.
 * Ошибочные строки уходят в products_rejected. Если их больше лимита, шаг и задание останавливаются.</li>
 * <li>applyStep — переносит строки файла из products_staging в products одной транзакцией.</li>
 * </ol>
 * Экземпляр задания определяют два параметра: путь к файлу и версия его содержимого. Склад, дата и смена — из пути.
 */
@Configuration
public class BatchConfiguration {

	public static final String JOB_NAME = "importProductJob";

	public static final String INPUT_FILE = "inputFile";

	public static final String FILE_VERSION = "fileVersion";

	public static final String WAREHOUSE = "warehouse";

	public static final String REPORT_DATE = "reportDate";

	public static final String SHIFT = "shift";

	/**
	 * Таймеры spring.batch.job и spring.batch.step (задание 5) и спаны задания и шагов (задание 6) создаются через
	 * Micrometer Observation. ObservationRegistry из контекста заданию и шагам передаёт BatchObservabilityBeanPostProcessor —
	 * его регистрирует автонастройка actuator (BatchObservationAutoConfiguration), свой бин не нужен.
	 * <p>
	 * Spring Batch 5.2 в AbstractJob.execute сам создаёт long task timer spring.batch.job.active с тегом
	 * spring.batch.job.active.name, а следом обработчик наблюдений Micrometer создаёт второй с тем же именем и тегами
	 * наблюдения (spring.batch.job.name, spring.batch.job.status). Реестр Prometheus требует у одного имени один набор
	 * тегов и отвергает второй с WARN «The meter (spring.batch.job.active) registration has failed». Фильтр заранее
	 * убирает дубль обработчика, остаётся таймер самого Spring Batch. На спаны фильтр не влияет: он отсекает только метр.
	 */
	@Bean
	static MeterFilter springBatchJobActiveDuplicateFilter() {
		return MeterFilter.deny(id -> "spring.batch.job.active".equals(id.getName())
				&& id.getTag("spring.batch.job.active.name") == null);
	}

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

	/**
	 * Переводчик по кодам PostgreSQL: 55P03 (lock_timeout) и 40P01 (deadlock) становятся CannotAcquireLockException
	 * и PessimisticLockingFailureException, то есть временными ошибками. Переводчик JdbcTemplate по умолчанию в Spring 6
	 * оставляет их UncategorizedSQLException (см. тест ExceptionTranslationTest).
	 */
	static NamedParameterJdbcTemplate translatingJdbc(DataSource dataSource) {
		JdbcTemplate jdbcTemplate = new JdbcTemplate(dataSource);
		jdbcTemplate.setExceptionTranslator(new SQLErrorCodeSQLExceptionTranslator(dataSource));
		return new NamedParameterJdbcTemplate(jdbcTemplate);
	}

	/**
	 * Load, первая половина: строки версии файла — в промежуточную таблицу. Повтор строки после перезапуска
	 * обновляет её; если productId в файле встречается дважды, остаётся более поздняя строка.
	 */
	@Bean
	@StepScope
	public JdbcBatchItemWriter<Product> stagingWriter(DataSource dataSource,
			@Value("#{stepExecution.jobExecution.jobInstance.instanceId}") Long instanceId) {
		return new JdbcBatchItemWriterBuilder<Product>().namedParametersJdbcTemplate(translatingJdbc(dataSource))
			.sql("""
					INSERT INTO products_staging (jobInstanceId, productId, productSku, productName, productAmount, productData)
					VALUES (:instance, :productId, :productSku, :productName, :productAmount, :productData)
					ON CONFLICT (jobInstanceId, productId) DO UPDATE SET
					    productSku = EXCLUDED.productSku,
					    productName = EXCLUDED.productName,
					    productAmount = EXCLUDED.productAmount,
					    productData = EXCLUDED.productData""")
			.itemSqlParameterSourceProvider(product -> new MapSqlParameterSource().addValue("instance", instanceId)
				.addValue("productId", product.productId())
				.addValue("productSku", product.productSku())
				.addValue("productName", product.productName())
				.addValue("productAmount", product.productAmount())
				.addValue("productData", product.productData()))
			.build();
	}

	/** Load, вторая половина: весь файл — в остатки одной транзакцией. */
	@Bean
	@StepScope
	public ApplyReportTasklet applyReportTasklet(DataSource dataSource, DataSourceTransactionManager transactionManager,
			ImportProperties props, RunningJobs runningJobs,
			@Value("#{stepExecution.jobExecution.jobInstance.instanceId}") Long instanceId,
			@Value("#{jobParameters['warehouse']}") String warehouse,
			@Value("#{jobParameters['reportDate']}") String reportDate, @Value("#{jobParameters['shift']}") Long shift) {
		return new ApplyReportTasklet(translatingJdbc(dataSource), transactionManager, instanceId,
				new ReportName(warehouse, ApplyReportTasklet.date(reportDate), shift.intValue()), props.retryLimit(),
				props.retryPause(), () -> !runningJobs.isRunning());
	}

	@Bean
	@StepScope
	public RejectedLineRecorder rejectedLineRecorder(JdbcTemplate jdbcTemplate,
			DataSourceTransactionManager transactionManager,
			@Value("#{jobParameters['inputFile']}") String inputFile,
			@Value("#{jobParameters['fileVersion']}") String fileVersion,
			@Value("#{stepExecution.jobExecutionId}") Long jobExecutionId, ImportMetrics metrics) {
		return new RejectedLineRecorder(jdbcTemplate, transactionManager, inputFile, fileVersion, jobExecutionId, metrics);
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
	public Job importProductJob(JobRepository jobRepository, Step loadStep, Step applyStep,
			JobCompletionNotificationListener listener, RunningJobs runningJobs) {
		return new JobBuilder(JOB_NAME, jobRepository)
			.validator(new DefaultJobParametersValidator(
					new String[] { INPUT_FILE, FILE_VERSION, WAREHOUSE, REPORT_DATE, SHIFT }, new String[0]))
			.listener(runningJobs)
			.listener(listener)
			.start(loadStep)
			.next(applyStep)
			.build();
	}

	@Bean
	public Step loadStep(JobRepository jobRepository, DataSourceTransactionManager transactionManager,
			FlatFileItemReader<ReportLine> reader, ProductItemProcessor processor, JdbcBatchItemWriter<Product> stagingWriter,
			RejectedLineRecorder rejectedLineRecorder, RejectedLinesSkipPolicy rejectedLinesSkipPolicy,
			RetryPauseListener retryPauseListener, ImportProperties props) {
		return new StepBuilder("loadStep", jobRepository)
			.<ReportLine, Product>chunk(props.chunkSize(), transactionManager)
			.reader(reader)
			.processor(processor)
			.writer(stagingWriter)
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

	/**
	 * Транзакцию применения ведёт сам шаг (TransactionTemplate в ApplyReportTasklet), чтобы повторять её после отката.
	 * Поэтому у шага ResourcelessTransactionManager: внешняя транзакция не держит второе соединение из пула.
	 */
	@Bean
	public Step applyStep(JobRepository jobRepository, ApplyReportTasklet applyReportTasklet) {
		return new StepBuilder("applyStep", jobRepository).tasklet(applyReportTasklet, new ResourcelessTransactionManager())
			.build();
	}

}
