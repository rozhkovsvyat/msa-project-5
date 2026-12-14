package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Clock;
import java.time.Instant;
import java.time.ZoneOffset;

import io.micrometer.core.instrument.observation.DefaultMeterObservationHandler;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationRegistry;
import org.junit.jupiter.api.Test;
import org.springframework.batch.core.ExitStatus;
import org.springframework.batch.core.JobExecution;
import org.springframework.batch.core.JobInstance;
import org.springframework.batch.core.JobParameters;
import org.springframework.batch.core.StepExecution;
import org.springframework.batch.core.observability.BatchJobContext;
import org.springframework.batch.core.observability.BatchJobObservation;
import org.springframework.batch.core.observability.BatchMetrics;
import org.springframework.batch.core.observability.BatchStepContext;
import org.springframework.batch.core.observability.BatchStepObservation;
import org.springframework.batch.core.observability.DefaultBatchJobObservationConvention;
import org.springframework.batch.core.observability.DefaultBatchStepObservationConvention;

class ImportMetricsTest {

	private final SimpleMeterRegistry registry = new SimpleMeterRegistry();

	private final ImportMetrics metrics = new ImportMetrics(registry,
			Clock.fixed(Instant.parse("2026-12-07T10:00:00Z"), ZoneOffset.UTC));

	@Test
	void everyOutcomeExistsWithZeroBeforeFirstImport() {
		// Тревога ImportJobFailed считает increase(): ряд ошибки должен существовать с нулём до первой ошибки.
		for (ImportOutcome outcome : ImportOutcome.values()) {
			assertThat(registry.get("import.outcomes").tag("outcome", outcome.name()).counter().count()).isZero();
		}
		assertThat(registry.get("import.outcomes").counters()).hasSize(ImportOutcome.values().length);
	}

	@Test
	void outcomeIncrementsOnlyItsSeries() {
		metrics.outcome(ImportOutcome.DATA_ERROR);
		metrics.outcome(ImportOutcome.DATA_ERROR);
		assertThat(registry.get("import.outcomes").tag("outcome", "DATA_ERROR").counter().count()).isEqualTo(2);
		assertThat(registry.get("import.outcomes").tag("outcome", "COMPLETED").counter().count()).isZero();
	}

	@Test
	void appliedAddsRowsAndSetsLastSuccessPerWarehouse() {
		metrics.applied("wh-01", 5, 4);
		metrics.applied("wh-01", 6, 6);
		metrics.applied("wh-02", 2, 1);
		assertThat(registry.get("import.rows.read").counter().count()).isEqualTo(13);
		assertThat(registry.get("import.rows.applied").counter().count()).isEqualTo(11);
		assertThat(registry.get("import.last.success.timestamp").tag("warehouse", "wh-01").gauge().value())
			.isEqualTo(Instant.parse("2026-12-07T10:00:00Z").getEpochSecond());
		assertThat(registry.get("import.last.success.timestamp").gauges()).hasSize(2);
	}

	@Test
	void springBatchJobTimerExistsWithZeroAndSpringBatchWritesIntoTheSameSeries() {
		// Тревога ImportJobSlow считает increase() по таймеру Spring Batch: ряд успешных заданий нужен с нулём до
		// первого задания, и Spring Batch должен писать в этот же ряд, а не создавать рядом второй.
		for (String status : ImportMetrics.JOB_TIMER_STATUSES) {
			assertThat(registry.get("spring.batch.job").tag("spring.batch.job.status", status).timer().count()).isZero();
		}

		// Так же, как AbstractJob.execute(): наблюдение задания с соглашением Spring Batch и обработчиком Micrometer.
		ObservationRegistry observations = ObservationRegistry.create();
		observations.observationConfig().observationHandler(new DefaultMeterObservationHandler(registry));
		JobExecution execution = new JobExecution(new JobInstance(1L, BatchConfiguration.JOB_NAME), 1L,
				new JobParameters());
		Observation observation = BatchMetrics
			.createObservation(BatchJobObservation.BATCH_JOB_OBSERVATION.getName(), new BatchJobContext(execution),
					observations)
			.observationConvention(new DefaultBatchJobObservationConvention())
			.start();
		execution.setExitStatus(ExitStatus.COMPLETED);
		observation.stop();

		assertThat(registry.get("spring.batch.job").timers()).hasSize(ImportMetrics.JOB_TIMER_STATUSES.size());
		assertThat(registry.get("spring.batch.job").tag("spring.batch.job.status", "COMPLETED").timer().count())
			.isEqualTo(1);
	}

	@Test
	void springBatchStepTimersExistWithZeroAndSpringBatchWritesIntoTheSameSeries() {
		// Панель «Среднее время шагов» считает rate(): ряды шагов нужны с нулём до первого задания, и Spring Batch
		// должен писать в них же. Иначе первый шаг после старта на дашборде не виден.
		for (String step : ImportMetrics.STEP_NAMES) {
			for (String status : ImportMetrics.JOB_TIMER_STATUSES) {
				assertThat(registry.get("spring.batch.step").tag("spring.batch.step.name", step)
					.tag("spring.batch.step.status", status).timer().count()).isZero();
			}
		}

		// Так же, как AbstractStep.execute(): наблюдение шага с соглашением Spring Batch и обработчиком Micrometer.
		ObservationRegistry observations = ObservationRegistry.create();
		observations.observationConfig().observationHandler(new DefaultMeterObservationHandler(registry));
		JobExecution jobExecution = new JobExecution(new JobInstance(1L, BatchConfiguration.JOB_NAME), 1L,
				new JobParameters());
		StepExecution stepExecution = new StepExecution("loadStep", jobExecution);
		Observation observation = BatchMetrics
			.createObservation(BatchStepObservation.BATCH_STEP_OBSERVATION.getName(),
					new BatchStepContext(stepExecution), observations)
			.observationConvention(new DefaultBatchStepObservationConvention())
			.start();
		stepExecution.setExitStatus(ExitStatus.COMPLETED);
		observation.stop();

		assertThat(registry.get("spring.batch.step").timers())
			.hasSize(ImportMetrics.STEP_NAMES.size() * ImportMetrics.JOB_TIMER_STATUSES.size());
		assertThat(registry.get("spring.batch.step").tag("spring.batch.step.name", "loadStep")
			.tag("spring.batch.step.status", "COMPLETED").timer().count()).isEqualTo(1);
	}

	@Test
	void rejectedLinesCount() {
		metrics.rejectedLine();
		metrics.rejectedLine();
		assertThat(registry.get("import.rejected.lines").counter().count()).isEqualTo(2);
	}

}
