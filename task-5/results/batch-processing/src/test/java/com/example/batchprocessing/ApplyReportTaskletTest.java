package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

import java.time.Duration;
import java.time.LocalDate;

import org.junit.jupiter.api.Test;
import org.mockito.ArgumentMatchers;

import org.springframework.batch.core.JobExecution;
import org.springframework.batch.core.JobInterruptedException;
import org.springframework.batch.core.StepContribution;
import org.springframework.batch.core.StepExecution;
import org.springframework.batch.core.scope.context.ChunkContext;
import org.springframework.batch.core.scope.context.StepContext;
import org.springframework.batch.repeat.RepeatStatus;
import org.springframework.batch.support.transaction.ResourcelessTransactionManager;
import org.springframework.dao.CannotAcquireLockException;
import org.springframework.jdbc.core.RowMapper;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.jdbc.core.namedparam.SqlParameterSource;

/**
 * Повторы шага применения: число попыток всего — retry-limit, как у чанка; остановка приложения прерывает повторы.
 */
class ApplyReportTaskletTest {

	private final NamedParameterJdbcTemplate jdbc = mock(NamedParameterJdbcTemplate.class);

	private final StepExecution step = new StepExecution("applyStep", new JobExecution(1L));

	// Счётчики вклада переносит в StepExecution сам TaskletStep, в тесте проверяется вклад.
	private final StepContribution contribution = new StepContribution(step);

	private ApplyReportTasklet tasklet(boolean stopping) {
		return new ApplyReportTasklet(jdbc, new ResourcelessTransactionManager(), 7L,
				new ReportName("wh-01", LocalDate.of(2026, 12, 4), 2), 3, Duration.ZERO, () -> stopping);
	}

	private RepeatStatus execute(ApplyReportTasklet tasklet) throws Exception {
		return tasklet.execute(contribution, new ChunkContext(new StepContext(step)));
	}

	@Test
	void retriesTransientErrorAndStoresCounts() throws Exception {
		when(jdbc.queryForObject(anyString(), any(SqlParameterSource.class),
				ArgumentMatchers.<RowMapper<ApplyReportTasklet.Counts>>any()))
			.thenThrow(new CannotAcquireLockException("lock_timeout"))
			.thenReturn(new ApplyReportTasklet.Counts(5, 3));

		assertThat(execute(tasklet(false))).isEqualTo(RepeatStatus.FINISHED);

		verify(jdbc, times(2)).queryForObject(anyString(), any(SqlParameterSource.class),
				ArgumentMatchers.<RowMapper<ApplyReportTasklet.Counts>>any());
		assertThat(contribution.getWriteCount()).isEqualTo(3);
		assertThat(step.getJobExecution().getExecutionContext().getLong(ApplyReportTasklet.APPLIED)).isEqualTo(3);
		assertThat(step.getJobExecution().getExecutionContext().getLong(ApplyReportTasklet.NOT_NEWER)).isEqualTo(2);
	}

	@Test
	void givesUpAfterRetryLimitAttempts() {
		when(jdbc.queryForObject(anyString(), any(SqlParameterSource.class),
				ArgumentMatchers.<RowMapper<ApplyReportTasklet.Counts>>any()))
			.thenThrow(new CannotAcquireLockException("lock_timeout"));

		assertThatThrownBy(() -> execute(tasklet(false))).isInstanceOf(CannotAcquireLockException.class);

		verify(jdbc, times(3)).queryForObject(anyString(), any(SqlParameterSource.class),
				ArgumentMatchers.<RowMapper<ApplyReportTasklet.Counts>>any());
	}

	@Test
	void stopsRetryingWhenApplicationStops() {
		when(jdbc.queryForObject(anyString(), any(SqlParameterSource.class),
				ArgumentMatchers.<RowMapper<ApplyReportTasklet.Counts>>any()))
			.thenThrow(new CannotAcquireLockException("lock_timeout"));

		assertThatThrownBy(() -> execute(tasklet(true))).isInstanceOf(JobInterruptedException.class);

		verify(jdbc, times(1)).queryForObject(anyString(), any(SqlParameterSource.class),
				ArgumentMatchers.<RowMapper<ApplyReportTasklet.Counts>>any());
	}

}
