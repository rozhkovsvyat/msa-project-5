package com.example.batchprocessing;

import java.time.Duration;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.BatchStatus;
import org.springframework.batch.core.JobExecution;
import org.springframework.batch.core.JobExecutionListener;
import org.springframework.batch.core.StepExecution;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

/** Итог загрузки одной строкой: статус, счётчики шага и время. Отсюда же в облаке уходит уведомление пользователю. */
@Component
public class JobCompletionNotificationListener implements JobExecutionListener {

	private static final Logger log = LoggerFactory.getLogger(JobCompletionNotificationListener.class);

	private final JdbcTemplate jdbcTemplate;

	public JobCompletionNotificationListener(JdbcTemplate jdbcTemplate) {
		this.jdbcTemplate = jdbcTemplate;
	}

	@Override
	public void beforeJob(JobExecution jobExecution) {
		log.info("Старт загрузки: файл {}, запуск {} (экземпляр задания {})",
				jobExecution.getJobParameters().getString(BatchConfiguration.INPUT_FILE), jobExecution.getId(),
				jobExecution.getJobInstance().getInstanceId());
	}

	@Override
	public void afterJob(JobExecution jobExecution) {
		long read = 0, written = 0, skipped = 0, commits = 0, rollbacks = 0;
		for (StepExecution step : jobExecution.getStepExecutions()) {
			read += step.getReadCount();
			written += step.getWriteCount();
			skipped += step.getSkipCount();
			commits += step.getCommitCount();
			rollbacks += step.getRollbackCount();
		}
		long millis = jobExecution.getStartTime() == null || jobExecution.getEndTime() == null ? -1
				: Duration.between(jobExecution.getStartTime(), jobExecution.getEndTime()).toMillis();

		log.info("Загрузка {}: файл {}, прочитано {}, записано {}, пропущено {}, коммитов {}, откатов {}, {} мс",
				jobExecution.getStatus(), jobExecution.getJobParameters().getString(BatchConfiguration.INPUT_FILE),
				read, written, skipped, commits, rollbacks, millis);

		if (jobExecution.getStatus() == BatchStatus.COMPLETED) {
			Long total = jdbcTemplate.queryForObject("SELECT count(*) FROM products", Long.class);
			log.info("!!! JOB FINISHED! В таблице products {} строк", total);
		}
		else {
			jobExecution.getAllFailureExceptions()
				.forEach(e -> log.error("Причина остановки: {}", e.toString()));
		}
	}

}
