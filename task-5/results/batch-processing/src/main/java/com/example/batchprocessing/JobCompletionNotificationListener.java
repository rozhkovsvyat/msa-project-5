package com.example.batchprocessing;

import java.time.Duration;
import java.util.concurrent.TimeUnit;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import io.micrometer.core.instrument.Metrics;
import io.micrometer.core.instrument.Timer;

import org.springframework.batch.core.BatchStatus;
import org.springframework.batch.core.JobExecution;
import org.springframework.batch.core.JobExecutionListener;
import org.springframework.batch.core.StepExecution;
import org.springframework.batch.item.ExecutionContext;
import org.springframework.dao.DataAccessException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

/**
 * Итог загрузки одной строкой: статус, счётчики шагов загрузки и применения, время. В облаке отсюда же уходит сообщение в report-processed.
 * В режиме cli (один запуск на процесс) дополнительно пишет, сколько времени ушло на чтение, обработку и запись:
 * таймеры Spring Batch spring.batch.item.read, spring.batch.item.process и spring.batch.chunk.write.
 */
@Component
public class JobCompletionNotificationListener implements JobExecutionListener {

	private static final Logger log = LoggerFactory.getLogger(JobCompletionNotificationListener.class);

	private static final String LOAD_STEP = "loadStep";

	private final ImportProperties props;

	private final JdbcTemplate jdbcTemplate;

	public JobCompletionNotificationListener(ImportProperties props, JdbcTemplate jdbcTemplate) {
		this.props = props;
		this.jdbcTemplate = jdbcTemplate;
	}

	@Override
	public void beforeJob(JobExecution jobExecution) {
		// При перезапуске контекст задания приходит из прошлого запуска: итог применения считаем только за этот запуск.
		ExecutionContext context = jobExecution.getExecutionContext();
		context.remove(ApplyReportTasklet.APPLIED);
		context.remove(ApplyReportTasklet.NOT_NEWER);
		context.remove(ApplyReportTasklet.APPLY_MS);
		log.info("Старт загрузки: файл {}, запуск {}, экземпляр задания {}",
				jobExecution.getJobParameters().getString(BatchConfiguration.INPUT_FILE), jobExecution.getId(),
				jobExecution.getJobInstance().getInstanceId());
	}

	@Override
	public void afterJob(JobExecution jobExecution) {
		long read = 0, staged = 0, commits = 0, rollbacks = 0;
		for (StepExecution step : jobExecution.getStepExecutions()) {
			if (LOAD_STEP.equals(step.getStepName())) {
				read += step.getReadCount();
				staged += step.getWriteCount();
			}
			commits += step.getCommitCount();
			rollbacks += step.getRollbackCount();
		}
		ExecutionContext context = jobExecution.getExecutionContext();
		String applied = context.containsKey(ApplyReportTasklet.APPLIED)
				? context.getLong(ApplyReportTasklet.APPLIED) + " (в остатках отчёт новее: "
						+ context.getLong(ApplyReportTasklet.NOT_NEWER) + ")"
				: "— (шаг применения в этом запуске не завершён)";
		long millis = jobExecution.getStartTime() == null || jobExecution.getEndTime() == null ? -1
				: Duration.between(jobExecution.getStartTime(), jobExecution.getEndTime()).toMillis();
		String inputFile = jobExecution.getJobParameters().getString(BatchConfiguration.INPUT_FILE);

		Long rejected = rejected(inputFile, jobExecution.getJobParameters().getString(BatchConfiguration.FILE_VERSION));
		// Числа итога — ещё и отдельными полями (пары ключ-значение SLF4J → поля JSON ECS): в Kibana по ним строятся
		// графики и фильтры без разбора текста сообщения (ADR-007).
		log.atInfo()
			.setMessage("Загрузка {}: файл {}, запуск {}, прочитано {}, в промежуточную таблицу {}, применено к остаткам {}, "
					+ "отклонённых строк версии файла {}, коммитов {}, откатов {}, {} мс")
			.addArgument(jobExecution.getStatus())
			.addArgument(inputFile)
			.addArgument(jobExecution.getId())
			.addArgument(read)
			.addArgument(staged)
			.addArgument(applied)
			.addArgument(rejected == null ? "неизвестно" : rejected)
			.addArgument(commits)
			.addArgument(rollbacks)
			.addArgument(millis)
			.addKeyValue("import.job_status", jobExecution.getStatus().name())
			.addKeyValue("import.job_execution_id", jobExecution.getId())
			.addKeyValue("import.rows_read", read)
			.addKeyValue("import.rows_applied",
					context.containsKey(ApplyReportTasklet.APPLIED) ? context.getLong(ApplyReportTasklet.APPLIED) : null)
			.addKeyValue("import.rows_rejected", rejected)
			.addKeyValue("event.duration", millis < 0 ? null : millis * 1_000_000L)
			.log();

		if (props.cliMode() && jobExecution.getStatus() == BatchStatus.COMPLETED) {
			log.info("Время шагов: чтение {} мс, обработка с поиском лояльности {} мс, запись в промежуточную таблицу {} мс, "
					+ "применение к остаткам {} мс", totalMillis("spring.batch.item.read"),
					totalMillis("spring.batch.item.process"), totalMillis("spring.batch.chunk.write"),
					context.containsKey(ApplyReportTasklet.APPLY_MS) ? context.getLong(ApplyReportTasklet.APPLY_MS) : -1);
		}
		if (jobExecution.getStatus() != BatchStatus.COMPLETED) {
			jobExecution.getAllFailureExceptions()
				.forEach(e -> log.error("Причина остановки: {}", ImportService.describe(e)));
		}
	}

	/**
	 * Отклонённые строки этой версии файла по products_rejected — то же число, что увидит сотрудник. Счётчик пропусков
	 * шага его не заменит: строку, на которой превышен лимит, он не считает, а после перезапуска начинает с нуля.
	 */
	private Long rejected(String inputFile, String fileVersion) {
		try {
			return jdbcTemplate.queryForObject(RejectedLinesSkipPolicy.COUNT_SQL, Long.class, inputFile, fileVersion);
		}
		catch (DataAccessException e) {
			log.warn("Число отклонённых строк файла {} не получено: {}", inputFile, e.getClass().getSimpleName());
			return null;
		}
	}

	private static long totalMillis(String timer) {
		return Math.round(Metrics.globalRegistry.find(timer)
			.timers()
			.stream()
			.mapToDouble((Timer t) -> t.totalTime(TimeUnit.MILLISECONDS))
			.sum());
	}

}
