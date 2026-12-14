package com.example.batchprocessing;

import static com.example.batchprocessing.BatchConfiguration.FILE_VERSION;
import static com.example.batchprocessing.BatchConfiguration.INPUT_FILE;

import java.time.Duration;
import java.time.LocalDateTime;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.stream.Collectors;

import javax.sql.DataSource;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.JobExecution;
import org.springframework.batch.core.JobInstance;
import org.springframework.batch.core.explore.JobExplorer;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.dao.DataAccessException;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.jdbc.datasource.DataSourceTransactionManager;
import org.springframework.stereotype.Service;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.TransactionException;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Плановая очистка промежуточной таблицы (БП5). Строки остаются в products_staging у загрузок,
 * остановленных на лимите ошибок, и у прерванных загрузок, которые никто не продолжил. Если у загрузки дольше
 * product-import.staging-retention (7 дней — столько подписка Pub/Sub хранит сообщения) не было ни запусков, ни фиксаций,
 * её строки удаляются.
 * <p>
 * Вместе со строками из JobRepository удаляется экземпляр задания с его запусками. Иначе повтор той же версии файла
 * продолжил бы загрузку с сохранённой позиции чтения, а строк до неё в промежуточной таблице уже нет: шаг применения
 * перенёс бы в остатки файл без начала. Без экземпляра та же версия загружается заново с первой строки. Отклонённые
 * строки в products_rejected остаются: по ним сотрудник исправляет файл.
 * <p>
 * Каждая загрузка чистится в своей транзакции SERIALIZABLE: проверка «давно не было запусков» и удаление идут в одной
 * транзакции. Если в это же время ту же версию файла начали продолжать, PostgreSQL отменит одну из двух пересекающихся
 * транзакций (создание запуска в Spring Batch тоже SERIALIZABLE). Тогда очистка пропустит загрузку до следующего раза,
 * а ImportService повторит создание запуска и увидит, что экземпляра больше нет. Пропускается любая ошибка БД на одной
 * загрузке: гонка с продолжением той же загрузки вероятнее всего даёт нарушение внешнего ключа, а обрывать из-за одной
 * загрузки очистку остальных нельзя. Недоступная БД видна раньше, на выборке кандидатов: тогда запрос очистки
 * заканчивается ошибкой, и MaintenanceController отвечает 503.
 * <p>
 * Время запусков Spring Batch пишет по часам JVM, поэтому порог считается по ним же, а не по часам БД.
 */
@Service
public class StagingCleanup {

	private static final Logger log = LoggerFactory.getLogger(StagingCleanup.class);

	/** Последняя активность загрузки: создание, старт, окончание и последняя фиксация её запусков и шагов. */
	private static final String LAST_ACTIVITY = """
			max(greatest(e.CREATE_TIME, e.START_TIME, e.END_TIME, e.LAST_UPDATED,
			             s.CREATE_TIME, s.START_TIME, s.END_TIME, s.LAST_UPDATED))""";

	private static final String CANDIDATES_SQL = """
			WITH activity AS (
			    SELECT e.JOB_INSTANCE_ID AS instance, %s AS lastActivity
			    FROM BATCH_JOB_EXECUTION e
			    LEFT JOIN BATCH_STEP_EXECUTION s ON s.JOB_EXECUTION_ID = e.JOB_EXECUTION_ID
			    GROUP BY e.JOB_INSTANCE_ID)
			SELECT st.jobInstanceId AS instance
			FROM products_staging st
			LEFT JOIN activity a ON a.instance = st.jobInstanceId
			GROUP BY st.jobInstanceId, a.lastActivity
			HAVING a.lastActivity IS NULL OR a.lastActivity < :threshold
			ORDER BY st.jobInstanceId""".formatted(LAST_ACTIVITY);

	private static final String INSTANCE_ACTIVITY_SQL = """
			SELECT %s
			FROM BATCH_JOB_EXECUTION e
			LEFT JOIN BATCH_STEP_EXECUTION s ON s.JOB_EXECUTION_ID = e.JOB_EXECUTION_ID
			WHERE e.JOB_INSTANCE_ID = :instance""".formatted(LAST_ACTIVITY);

	private final NamedParameterJdbcTemplate jdbc;

	private final TransactionTemplate tx;

	private final JobExplorer jobExplorer;

	private final JobRepository jobRepository;

	private final ImportProperties props;

	public StagingCleanup(DataSource dataSource, DataSourceTransactionManager transactionManager, JobExplorer jobExplorer,
			JobRepository jobRepository, ImportProperties props) {
		this.jdbc = BatchConfiguration.translatingJdbc(dataSource);
		this.tx = new TransactionTemplate(transactionManager);
		this.tx.setIsolationLevel(TransactionDefinition.ISOLATION_SERIALIZABLE);
		this.jobExplorer = jobExplorer;
		this.jobRepository = jobRepository;
		this.props = props;
	}

	/**
	 * @param loads   сколько загрузок очищено
	 * @param rows    сколько строк удалено из промежуточной таблицы
	 * @param skipped сколько загрузок пропущено после ошибки БД: они повторятся при следующей очистке
	 */
	public record Summary(int loads, long rows, int skipped, LocalDateTime threshold) {

		public String text() {
			return "очистка промежуточной таблицы: удалено загрузок " + loads + ", строк " + rows
					+ ", пропущено из-за параллельных запусков " + skipped + "; удаляются загрузки без запусков и фиксаций с "
					+ threshold.withNano(0);
		}

	}

	private record Cleaned(long rows, String description) {
	}

	public Summary run() {
		LocalDateTime threshold = LocalDateTime.now().minus(props.stagingRetention());
		List<Long> candidates = jdbc.queryForList(CANDIDATES_SQL, Map.of("threshold", threshold), Long.class);
		Duration retention = props.stagingRetention();
		log.info("Очистка промежуточной таблицы: загрузок без запусков и фиксаций дольше {} (с {}) — {}",
				retention.toHoursPart() == 0 && retention.toMinutesPart() == 0 ? retention.toDays() + " сут." : retention,
				threshold.withNano(0), candidates.size());
		int loads = 0;
		long rows = 0;
		int skipped = 0;
		for (long instanceId : candidates) {
			try {
				Cleaned cleaned = tx.execute(status -> clean(instanceId, threshold));
				if (cleaned == null) {
					log.info("Очистка: загрузка {} продолжилась после выборки, не трогаю", instanceId);
					continue;
				}
				loads++;
				rows += cleaned.rows();
				log.info("Очистка: загрузка {} ({}) — удалено строк промежуточной таблицы {}, экземпляр задания и его запуски "
						+ "удалены из JobRepository", instanceId, cleaned.description(), cleaned.rows());
			}
			catch (DataAccessException | TransactionException e) {
				// Любая ошибка на одной загрузке — например отменённая SERIALIZABLE транзакция или нарушение внешнего
				// ключа при гонке с продолжением той же загрузки — не обрывает очистку остальных. Загрузка пропустит
				// свой срок и в следующий раз. Недоступная БД до сюда не доходит: выборка кандидатов падает раньше.
				skipped++;
				log.warn("Очистка: загрузка {} пропущена после ошибки БД ({}), повторится при следующей очистке",
						instanceId, ImportService.firstLine(e));
			}
		}
		Summary summary = new Summary(loads, rows, skipped, threshold);
		log.info("Итог очистки: {}", summary.text());
		return summary;
	}

	/** @return null, если у загрузки появилась активность после выборки */
	private Cleaned clean(long instanceId, LocalDateTime threshold) {
		Map<String, Long> params = Map.of("instance", instanceId);
		LocalDateTime last = jdbc.queryForObject(INSTANCE_ACTIVITY_SQL, params, LocalDateTime.class);
		if (last != null && !last.isBefore(threshold)) {
			return null;
		}
		String description = "запусков в JobRepository нет";
		JobInstance instance = jobExplorer.getJobInstance(instanceId);
		if (instance != null) {
			description = describe(jobRepository.findJobExecutions(instance), last);
			jobRepository.deleteJobInstance(instance);
		}
		long rows = jdbc.update("DELETE FROM products_staging WHERE jobInstanceId = :instance", params);
		return new Cleaned(rows, description);
	}

	/** Описание загрузки для лога очистки: путь, версия, статусы запусков и последняя активность. */
	private static String describe(List<JobExecution> executions, LocalDateTime last) {
		JobExecution latest = executions.stream().max(Comparator.comparing(JobExecution::getId)).orElse(null);
		if (latest == null) {
			return "запусков нет";
		}
		String statuses = executions.stream()
			.sorted(Comparator.comparing(JobExecution::getId))
			.map(e -> e.getId() + " " + e.getStatus())
			.collect(Collectors.joining(", "));
		String version = latest.getJobParameters().getString(FILE_VERSION);
		return latest.getJobParameters().getString(INPUT_FILE) + ", версия "
				+ (version == null ? "—" : version.substring(0, Math.min(version.length(), 19))) + ", запуски: " + statuses
				+ ", последняя активность " + (last == null ? "—" : last.withNano(0));
	}

}
