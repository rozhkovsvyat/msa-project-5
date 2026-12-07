package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

import java.time.Duration;
import java.time.ZoneId;

import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import org.junit.jupiter.api.Test;
import org.springframework.batch.core.Job;
import org.springframework.batch.core.launch.JobLauncher;
import org.springframework.batch.core.launch.JobOperator;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.core.io.ResourceLoader;

/** Неожиданная ошибка (не БД) не проходит мимо итога: есть исход INFRA_ERROR и счётчик для тревоги ImportJobFailed. */
class ImportServiceUnexpectedErrorTest {

	@Test
	void unexpectedRuntimeExceptionEndsAsInfraErrorAndIsCounted() {
		ImportProperties props = new ImportProperties("service", "file:/data/wh-01/2026-11-30_1.csv", "file:/data/",
				500, 10, 3, Duration.ofSeconds(1), Duration.ofSeconds(60), Duration.ofSeconds(8), 5,
				ZoneId.of("Europe/Moscow"), Duration.ofDays(7));
		ResourceLoader resourceLoader = mock(ResourceLoader.class);
		when(resourceLoader.getResource(anyString())).thenThrow(new IllegalStateException("неожиданная ошибка"));
		SimpleMeterRegistry registry = new SimpleMeterRegistry();
		RunningJobs runningJobs = new RunningJobs(mock(JobOperator.class), props);
		runningJobs.start(); // как SmartLifecycle при старте приложения: загрузки принимаются
		ImportService service = new ImportService(mock(JobLauncher.class), mock(Job.class), mock(JobRepository.class),
				resourceLoader, props, runningJobs, new ImportMetrics(registry));

		ImportService.Result result = service.importFile("file:/data/wh-01/2026-11-30_1.csv");

		assertThat(result.outcome()).isEqualTo(ImportOutcome.INFRA_ERROR);
		assertThat(registry.get("import.outcomes").tag("outcome", "INFRA_ERROR").counter().count()).isEqualTo(1);
	}

}
