package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Clock;
import java.time.Instant;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;

import io.micrometer.core.instrument.LongTaskTimer;
import io.micrometer.core.instrument.Tag;
import io.micrometer.core.instrument.observation.DefaultMeterObservationHandler;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationRegistry;
import io.micrometer.prometheusmetrics.PrometheusConfig;
import io.micrometer.prometheusmetrics.PrometheusMeterRegistry;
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

/**
 * Метры Spring Batch в реестре Prometheus. Простой реестр принимает метры с одним именем и разными тегами, реестр
 * Prometheus — нет: второй он отвергает с WARN «The meter (...) registration has failed». Поэтому здесь реестр
 * Prometheus, а задание проходит так же, как в AbstractJob.execute().
 */
class SpringBatchPrometheusMetersTest {

	private final PrometheusMeterRegistry prometheus = new PrometheusMeterRegistry(PrometheusConfig.DEFAULT);

	private final List<String> failures = new ArrayList<>();

	@Test
	void withoutFilterPrometheusRejectsSecondJobActiveTimer() {
		// Контрольный случай: без фильтра воспроизводится WARN из первого задания после старта.
		runJobLikeAbstractJob();

		assertThat(failures).singleElement().asString().startsWith("spring.batch.job.active:");
	}

	@Test
	void withFilterAllSpringBatchMetersRegisterAndJobActiveTimerIsSpringBatchOwn() {
		prometheus.config().meterFilter(BatchConfiguration.springBatchJobActiveDuplicateFilter());

		runJobLikeAbstractJob();

		assertThat(failures).isEmpty();
		assertThat(prometheus.find("spring.batch.job.active").longTaskTimers()).singleElement()
			.extracting(timer -> timer.getId().getTag("spring.batch.job.active.name"))
			.isEqualTo(BatchConfiguration.JOB_NAME);
		// Заранее созданные ряды и ряды Spring Batch — одни и те же, второго набора тегов нет.
		assertThat(prometheus.get("spring.batch.job").tag("spring.batch.job.status", "COMPLETED").timer().count())
			.isEqualTo(1);
		assertThat(prometheus.get("spring.batch.step")
			.tag("spring.batch.step.name", "loadStep")
			.tag("spring.batch.step.status", "COMPLETED")
			.timer()
			.count()).isEqualTo(1);
	}

	/** Свои ряды, затем как AbstractJob: long task timer Spring Batch, наблюдение задания, наблюдение шага. */
	private void runJobLikeAbstractJob() {
		prometheus.config().onMeterRegistrationFailed((id, reason) -> failures.add(id.getName() + ": " + reason));
		new ImportMetrics(prometheus, Clock.fixed(Instant.parse("2026-12-07T10:00:00Z"), ZoneOffset.UTC));
		ObservationRegistry observations = ObservationRegistry.create();
		observations.observationConfig().observationHandler(new DefaultMeterObservationHandler(prometheus));
		JobExecution execution = new JobExecution(new JobInstance(1L, BatchConfiguration.JOB_NAME), 1L,
				new JobParameters());

		LongTaskTimer.Sample active = BatchMetrics
			.createLongTaskTimer(prometheus, "job.active", "Active jobs",
					Tag.of("spring.batch.job.active.name", BatchConfiguration.JOB_NAME))
			.start();
		Observation job = BatchMetrics
			.createObservation(BatchJobObservation.BATCH_JOB_OBSERVATION.getName(), new BatchJobContext(execution),
					observations)
			.observationConvention(new DefaultBatchJobObservationConvention())
			.start();

		StepExecution stepExecution = new StepExecution("loadStep", execution);
		Observation step = BatchMetrics
			.createObservation(BatchStepObservation.BATCH_STEP_OBSERVATION.getName(),
					new BatchStepContext(stepExecution), observations)
			.observationConvention(new DefaultBatchStepObservationConvention())
			.start();
		stepExecution.setExitStatus(ExitStatus.COMPLETED);
		step.stop();

		execution.setExitStatus(ExitStatus.COMPLETED);
		job.stop();
		active.stop();
	}

}
