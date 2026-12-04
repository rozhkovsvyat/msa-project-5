package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.verify;

import java.time.Duration;
import java.time.ZoneId;

import org.junit.jupiter.api.Test;

import org.springframework.batch.core.JobExecution;
import org.springframework.batch.core.launch.JobOperator;

/**
 * Остановка приложения: новые загрузки не начинаются, идущие останавливаются, остановка ждёт их итога.
 */
class RunningJobsTest {

	private final JobOperator jobOperator = mock(JobOperator.class);

	private final RunningJobs runningJobs = new RunningJobs(jobOperator, new ImportProperties("service",
			"file:/data/wh-01/2026-11-30_1.csv", "file:/data/", 500, 10, 3, Duration.ofSeconds(1), Duration.ofSeconds(60),
			Duration.ofSeconds(8), 5, ZoneId.of("Europe/Moscow"), Duration.ofDays(7)));

	@Test
	void refusesNewImportsAfterStop() {
		runningJobs.start();
		assertThat(runningJobs.tryEnter()).isTrue();
		runningJobs.leave();

		runningJobs.stop();

		assertThat(runningJobs.tryEnter()).isFalse();
		assertThat(runningJobs.isRunning()).isFalse();
	}

	@Test
	void stopsRunningJobAndWaitsForItsResult() throws Exception {
		runningJobs.start();
		assertThat(runningJobs.tryEnter()).isTrue();
		JobExecution execution = new JobExecution(42L);
		runningJobs.beforeJob(execution);
		assertThat(runningJobs.isRunningHere(42L)).isTrue();
		// Загрузка замечает остановку на границе чанка через 300 мс и возвращает итог.
		doAnswer(invocation -> {
			new Thread(() -> {
				sleep(300);
				runningJobs.afterJob(execution);
				runningJobs.leave();
			}).start();
			return true;
		}).when(jobOperator).stop(42L);

		long started = System.nanoTime();
		runningJobs.stop();
		long waitedMillis = Duration.ofNanos(System.nanoTime() - started).toMillis();

		verify(jobOperator).stop(42L);
		assertThat(waitedMillis).isBetween(250L, 5000L);
		assertThat(runningJobs.isRunningHere(42L)).isFalse();
		assertThat(runningJobs.tryEnter()).isFalse();
	}

	private static void sleep(long millis) {
		try {
			Thread.sleep(millis);
		}
		catch (InterruptedException e) {
			Thread.currentThread().interrupt();
		}
	}

}
