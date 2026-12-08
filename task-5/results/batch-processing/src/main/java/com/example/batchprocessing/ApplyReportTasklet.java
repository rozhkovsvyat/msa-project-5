package com.example.batchprocessing;

import java.sql.Types;
import java.time.Duration;
import java.time.LocalDate;
import java.util.function.BooleanSupplier;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.JobInterruptedException;
import org.springframework.batch.core.StepContribution;
import org.springframework.batch.core.scope.context.ChunkContext;
import org.springframework.batch.core.step.tasklet.Tasklet;
import org.springframework.batch.item.ExecutionContext;
import org.springframework.batch.repeat.RepeatStatus;
import org.springframework.dao.TransientDataAccessException;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Шаг применения: строки версии файла из products_staging переносятся в products одной командой SQL, то есть одной
 * транзакцией, и в ней же удаляются из промежуточной таблицы. Поэтому остатки меняются только целым файлом: если шаг
 * загрузки остановился на лимите ошибок, этот шаг не выполняется и products не меняется.
 * <p>
 * Строка остатка обновляется, только если отчёт не старее того, из которого она записана: сравниваются дата и номер
 * смены. Тот же отчёт (исправленная версия файла той же смены) обновляет строку.
 * <p>
 * Повтор шага безопасен: если транзакция применения зафиксирована, промежуточных строк уже нет, и повтор ничего
 * не меняет. Временную ошибку БД (ожидание блокировки, deadlock) шаг повторяет после отката с паузой, всего попыток —
 * product-import.retry-limit, как у чанка. Остановку приложения шаг замечает между попытками и завершается со
 * статусом STOPPED.
 */
public class ApplyReportTasklet implements Tasklet {

	private static final Logger log = LoggerFactory.getLogger(ApplyReportTasklet.class);

	static final String APPLIED = "applied";

	static final String NOT_NEWER = "notNewer";

	static final String APPLY_MS = "applyMs";

	// Одна команда: строки версии файла удаляются из промежуточной таблицы и те же строки вставляются в остатки.
	// Поэтому «сколько перенесено» и «сколько применено» всегда про одни и те же строки, а повтор после фиксации
	// ничего не находит. Порядок по productId: две загрузки одного склада берут блокировки строк в одном порядке.
	private static final String APPLY_SQL = """
			WITH moved AS (
			    DELETE FROM products_staging WHERE jobInstanceId = :instance
			    RETURNING productId, productSku, productName, productAmount, productData),
			applied AS (
			    INSERT INTO products (warehouse, productId, productSku, productName, productAmount, productData,
			                          reportDate, shift, updatedAt)
			    SELECT :warehouse, productId, productSku, productName, productAmount, productData, :reportDate, :shift, now()
			    FROM moved
			    ORDER BY productId
			    ON CONFLICT (warehouse, productId) DO UPDATE SET
			        productSku = EXCLUDED.productSku,
			        productName = EXCLUDED.productName,
			        productAmount = EXCLUDED.productAmount,
			        productData = EXCLUDED.productData,
			        reportDate = EXCLUDED.reportDate,
			        shift = EXCLUDED.shift,
			        updatedAt = now()
			    WHERE (products.reportDate, products.shift) <= (EXCLUDED.reportDate, EXCLUDED.shift)
			    RETURNING 1)
			SELECT (SELECT count(*) FROM moved) AS staged, (SELECT count(*) FROM applied) AS applied""";

	private static final long MAX_PAUSE_MS = 10_000;

	private final NamedParameterJdbcTemplate jdbc;

	private final TransactionTemplate tx;

	private final long instanceId;

	private final ReportName report;

	private final int retryLimit;

	private final Duration retryPause;

	private final BooleanSupplier stopping;

	public ApplyReportTasklet(NamedParameterJdbcTemplate jdbc, PlatformTransactionManager transactionManager,
			long instanceId, ReportName report, int retryLimit, Duration retryPause, BooleanSupplier stopping) {
		this.jdbc = jdbc;
		this.tx = new TransactionTemplate(transactionManager);
		this.instanceId = instanceId;
		this.report = report;
		this.retryLimit = retryLimit;
		this.retryPause = retryPause;
		this.stopping = stopping;
	}

	record Counts(long staged, long applied) {
	}

	@Override
	public RepeatStatus execute(StepContribution contribution, ChunkContext chunkContext) throws Exception {
		for (int attempt = 1;; attempt++) {
			long started = System.nanoTime();
			try {
				Counts counts = tx.execute(status -> apply());
				long ms = Duration.ofNanos(System.nanoTime() - started).toMillis();
				long notNewer = counts.staged() - counts.applied();
				log.info("Отчёт применён к остаткам ({}): строк файла {}, применено {}, не применено — в остатках отчёт новее: {}, {} мс",
						report, counts.staged(), counts.applied(), notNewer, ms);
				contribution.incrementWriteCount(counts.applied());
				ExecutionContext job = chunkContext.getStepContext().getStepExecution().getJobExecution().getExecutionContext();
				job.putLong(APPLIED, counts.applied());
				job.putLong(NOT_NEWER, notNewer);
				job.putLong(APPLY_MS, ms);
				return RepeatStatus.FINISHED;
			}
			catch (TransientDataAccessException e) {
				// retryLimit — число попыток всего, как у повторов чанка в шаге загрузки.
				if (attempt >= retryLimit) {
					log.warn("Временная ошибка БД при применении отчёта, попытка {} из {}: {}. Транзакция откатана, попытки исчерпаны",
							attempt, retryLimit, ImportService.firstLine(e));
					throw e;
				}
				if (stopping.getAsBoolean()) {
					log.warn("Временная ошибка БД при применении отчёта, попытка {} из {}: {}. Транзакция откатана, приложение останавливается",
							attempt, retryLimit, ImportService.firstLine(e));
					throw new JobInterruptedException("приложение останавливается, применение отчёта не повторяю");
				}
				long pause = Math.min(retryPause.toMillis() << Math.min(attempt - 1, 10), MAX_PAUSE_MS);
				log.warn("Временная ошибка БД при применении отчёта, попытка {} из {}: {}. Транзакция откатана, пауза {} мс",
						attempt, retryLimit, ImportService.firstLine(e), pause);
				Thread.sleep(pause);
				if (stopping.getAsBoolean()) {
					throw new JobInterruptedException("приложение останавливается, применение отчёта не повторяю");
				}
			}
		}
	}

	private Counts apply() {
		MapSqlParameterSource params = new MapSqlParameterSource().addValue("instance", instanceId)
			.addValue("warehouse", report.warehouse())
			.addValue("reportDate", report.reportDate(), Types.DATE)
			.addValue("shift", report.shift());
		return jdbc.queryForObject(APPLY_SQL, params,
				(rs, row) -> new Counts(rs.getLong("staged"), rs.getLong("applied")));
	}

	static LocalDate date(String iso) {
		return LocalDate.parse(iso);
	}

}
