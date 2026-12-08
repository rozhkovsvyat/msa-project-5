package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;

import java.time.Duration;
import java.time.ZoneId;

import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.springframework.batch.core.Job;
import org.springframework.batch.core.launch.JobLauncher;
import org.springframework.batch.core.launch.JobOperator;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.core.io.ResourceLoader;

/**
 * Путь внутри бакета, который выходит за его пределы (в том числе через %2e%2e — Spring декодирует его при открытии
 * файла), заканчивается BAD_NAME до чтения файла и попадает в счётчик исходов. Так и для push-запроса, и для режима
 * cli. Ревью 08.12.2026.
 */
class ImportServicePathTest {

	@ParameterizedTest
	@ValueSource(strings = { "file:/data/%2e%2e/%2e%2e/tmp/wh-01/2026-11-30_1.csv",
			"file:/data/wh-01/../../etc/wh-01/2026-11-30_1.csv", "file:/data/wh-01\\2026-11-30_1.csv" })
	void pathEscapingBucketEndsAsBadNameWithoutReadingFile(String inputFile) {
		ImportProperties props = new ImportProperties("service", "file:/data/wh-01/2026-11-30_1.csv", "file:/data/",
				500, 10, 3, Duration.ofSeconds(1), Duration.ofSeconds(60), Duration.ofSeconds(8), 5,
				ZoneId.of("Europe/Moscow"), Duration.ofDays(7));
		ResourceLoader resourceLoader = mock(ResourceLoader.class);
		SimpleMeterRegistry registry = new SimpleMeterRegistry();
		RunningJobs runningJobs = new RunningJobs(mock(JobOperator.class), props);
		runningJobs.start(); // как SmartLifecycle при старте приложения: загрузки принимаются
		ImportService service = new ImportService(mock(JobLauncher.class), mock(Job.class), mock(JobRepository.class),
				resourceLoader, props, runningJobs, new ImportMetrics(registry));

		ImportService.Result result = service.importFile(inputFile);

		assertThat(result.outcome()).isEqualTo(ImportOutcome.BAD_NAME);
		verify(resourceLoader, never()).getResource(anyString());
		assertThat(registry.get("import.outcomes").tag("outcome", "BAD_NAME").counter().count()).isEqualTo(1);
	}

}
