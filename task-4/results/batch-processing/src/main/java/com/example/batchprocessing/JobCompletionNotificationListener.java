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
import org.springframework.dao.DataAccessException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

/**
 * Итог загрузки одной строкой: статус, счётчики шага и время. В облаке отсюда же уходит сообщение в report-processed.
 * В режиме cli (один запуск на процесс) дополнительно пишет, сколько времени ушло на чтение, обработку и запись:
 * таймеры Spring Batch spring.batch.item.read, spring.batch.item.process и spring.batch.chunk.write.
 */
@Component
public class JobCompletionNotificationListener implements JobExecutionListener {

	private static final Logger log = LoggerFactory.getLogger(JobCompletionNotificationListener.class);

	private final ImportProperties props;

	private final JdbcTemplate jdbcTemplate;

	public JobCompletionNotificationListener(ImportProperties props, JdbcTemplate jdbcTemplate) {
		this.props = props;
		this.jdbcTemplate = jdbcTemplate;
	}

	@Override
	public void beforeJob(JobExecution jobExecution) {
		log.info("Старт загрузки: файл {}, запуск {}, экземпляр задания {}",
				jobExecution.getJobParameters().getString(BatchConfiguration.INPUT_FILE), jobExecution.getId(),
				jobExecution.getJobInstance().getInstanceId());
	}

	@Override
	public void afterJob(JobExecution jobExecution) {
		long read = 0, written = 0, commits = 0, rollbacks = 0;
		for (StepExecution step : jobExecution.getStepExecutions()) {
			read += step.getReadCount();
			written += step.getWriteCount();
			commits += step.getCommitCount();
			rollbacks += step.getRollbackCount();
		}
		long millis = jobExecution.getStartTime() == null || jobExecution.getEndTime() == null ? -1
				: Duration.between(jobExecution.getStartTime(), jobExecution.getEndTime()).toMillis();
		String inputFile = jobExecution.getJobParameters().getString(BatchConfiguration.INPUT_FILE);

		log.info("Загрузка {}: файл {}, запуск {}, прочитано {}, записано {}, отклонённых строк версии файла {}, "
				+ "коммитов {}, откатов {}, {} мс", jobExecution.getStatus(), inputFile, jobExecution.getId(), read,
				written, rejected(inputFile, jobExecution.getJobParameters().getString(BatchConfiguration.FILE_VERSION)),
				commits, rollbacks, millis);

		if (props.cliMode() && jobExecution.getStatus() == BatchStatus.COMPLETED) {
			log.info("Время шага: чтение {} мс, обработка с поиском лояльности {} мс, запись {} мс",
					totalMillis("spring.batch.item.read"), totalMillis("spring.batch.item.process"),
					totalMillis("spring.batch.chunk.write"));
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
	private String rejected(String inputFile, String fileVersion) {
		try {
			return String.valueOf(jdbcTemplate.queryForObject(RejectedLinesSkipPolicy.COUNT_SQL, Long.class, inputFile,
					fileVersion));
		}
		catch (DataAccessException e) {
			return "неизвестно (" + e.getClass().getSimpleName() + ")";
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
