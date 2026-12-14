package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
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
import org.springframework.core.io.Resource;
import org.springframework.core.io.ResourceLoader;

/**
 * Версии файла в хранилище нет, хотя событие о нём пришло. Итог FILE_NOT_FOUND отвечает push-подписке кодом 400, как
 * BAD_NAME и FUTURE_DATE: Pub/Sub не считает такой ответ подтверждением, доставляет сообщение ещё раз, а после лимита
 * доставок оно уходит в топик недоставленных, где его разберут. Подтверждать этот исход кодом 200 нельзя — тогда
 * расхождение «событие есть, файла нет» осталось бы только в логе. Клиенту /imports — 404.
 */
class ImportServiceMissingFileTest {

	private static final String MISSING = "file:/data/wh-missing/2026-11-30_1.csv";

	private static ImportProperties props() {
		return new ImportProperties("service", MISSING, "file:/data/", 500, 10, 3, Duration.ofSeconds(1),
				Duration.ofSeconds(60), Duration.ofSeconds(8), 5, ZoneId.of("Europe/Moscow"), Duration.ofDays(7));
	}

	private static ImportService service(ResourceLoader resourceLoader, ImportProperties props,
			SimpleMeterRegistry registry) {
		RunningJobs runningJobs = new RunningJobs(mock(JobOperator.class), props);
		runningJobs.start(); // как SmartLifecycle при старте приложения: загрузки принимаются
		return new ImportService(mock(JobLauncher.class), mock(Job.class), mock(JobRepository.class), resourceLoader,
				props, runningJobs, new ImportMetrics(registry));
	}

	@Test
	void missingFileVersionIsNotAcknowledged() {
		Resource resource = mock(Resource.class);
		when(resource.exists()).thenReturn(false);
		ResourceLoader resourceLoader = mock(ResourceLoader.class);
		when(resourceLoader.getResource(MISSING)).thenReturn(resource);
		SimpleMeterRegistry registry = new SimpleMeterRegistry();

		ImportService.Result result = service(resourceLoader, props(), registry).importFile(MISSING);

		assertThat(result.outcome()).isEqualTo(ImportOutcome.FILE_NOT_FOUND);
		// Не 2xx: Pub/Sub доставит сообщение ещё раз, и после лимита доставок оно попадёт в топик недоставленных.
		assertThat(result.outcome().httpStatus()).isEqualTo(400);
		assertThat(result.outcome().apiStatus()).isEqualTo(404);
		assertThat(result.outcome().exitCode()).isEqualTo(1);
		// Исход попадает в счётчик, по которому горят тревога ImportJobFailed и панель ошибок push-запросов.
		assertThat(registry.get("import.outcomes").tag("outcome", "FILE_NOT_FOUND").counter().count()).isEqualTo(1);
	}

	@Test
	void missingFileAnswersLikeOtherUnrecoverableOutcomes() {
		// BAD_NAME и FUTURE_DATE уже уходят в топик недоставленных тем же ответом 400.
		assertThat(ImportOutcome.FILE_NOT_FOUND.httpStatus()).isEqualTo(ImportOutcome.BAD_NAME.httpStatus())
			.isEqualTo(ImportOutcome.FUTURE_DATE.httpStatus());
		// Временные исходы по-прежнему отвечают 503, чтобы доставка повторилась без ухода в топик недоставленных.
		assertThat(ImportOutcome.INFRA_ERROR.httpStatus()).isEqualTo(503);
	}

}
