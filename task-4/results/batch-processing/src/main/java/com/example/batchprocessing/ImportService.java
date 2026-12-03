package com.example.batchprocessing;

import static com.example.batchprocessing.BatchConfiguration.FILE_VERSION;
import static com.example.batchprocessing.BatchConfiguration.INPUT_FILE;
import static com.example.batchprocessing.BatchConfiguration.JOB_NAME;

import java.io.IOException;
import java.sql.SQLException;
import java.time.Duration;
import java.time.LocalDateTime;
import java.util.Objects;
import java.util.concurrent.ThreadLocalRandom;
import java.util.stream.Stream;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.BatchStatus;
import org.springframework.batch.core.ExitStatus;
import org.springframework.batch.core.Job;
import org.springframework.batch.core.JobExecution;
import org.springframework.batch.core.JobInstance;
import org.springframework.batch.core.JobParameters;
import org.springframework.batch.core.JobParametersBuilder;
import org.springframework.batch.core.JobParametersInvalidException;
import org.springframework.batch.core.StepExecution;
import org.springframework.batch.core.launch.JobLauncher;
import org.springframework.batch.core.repository.JobExecutionAlreadyRunningException;
import org.springframework.batch.core.repository.JobInstanceAlreadyCompleteException;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.batch.core.repository.JobRestartException;
import org.springframework.batch.core.step.skip.SkipLimitExceededException;
import org.springframework.core.io.Resource;
import org.springframework.core.io.ResourceLoader;
import org.springframework.dao.ConcurrencyFailureException;
import org.springframework.dao.DataAccessException;
import org.springframework.dao.DuplicateKeyException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.TransactionException;

/**
 * Загрузка одного файла: версия файла, продолжение прерванного запуска, запуск задания и итог.
 * Общая часть для режима cli (контейнер на файл) и режима service (push-запросы Pub/Sub).
 */
@Service
public class ImportService {

	private static final Logger log = LoggerFactory.getLogger(ImportService.class);

	private final JobLauncher jobLauncher;

	private final Job importProductJob;

	private final JobRepository jobRepository;

	private final ResourceLoader resourceLoader;

	private final ImportProperties props;

	private final RunningJobs runningJobs;

	public ImportService(JobLauncher jobLauncher, Job importProductJob, JobRepository jobRepository,
			ResourceLoader resourceLoader, ImportProperties props, RunningJobs runningJobs) {
		this.jobLauncher = jobLauncher;
		this.importProductJob = importProductJob;
		this.jobRepository = jobRepository;
		this.resourceLoader = resourceLoader;
		this.props = props;
		this.runningJobs = runningJobs;
	}

	public record Result(ImportOutcome outcome, String inputFile, String fileVersion) {

		public String summary() {
			return outcome + ": " + inputFile + " — " + outcome.description();
		}

	}

	public Result importFile(String inputFile) {
		if (!runningJobs.tryEnter()) {
			log.warn("Приложение останавливается, загрузку файла {} не начинаю", inputFile);
			return finish(new Result(ImportOutcome.SHUTTING_DOWN, inputFile, null));
		}
		try {
			Resource resource = resourceLoader.getResource(inputFile);
			String version;
			try {
				if (!resource.exists()) {
					log.error("Файл {} не найден", inputFile);
					return finish(new Result(ImportOutcome.FILE_NOT_FOUND, inputFile, null));
				}
				version = FileVersions.sha256(resource);
			}
			catch (IOException e) {
				log.error("Не удалось прочитать файл {}: {}", inputFile, e.toString());
				return finish(new Result(ImportOutcome.INFRA_ERROR, inputFile, null));
			}
			JobParameters params = new JobParametersBuilder().addString(INPUT_FILE, inputFile, true)
				.addString(FILE_VERSION, version, true)
				.toJobParameters();
			return finish(new Result(launch(inputFile, params), inputFile, version));
		}
		finally {
			runningJobs.leave();
		}
	}

	private Result finish(Result result) {
		log.info("Итог по файлу {} (версия {}): {}, код выхода {}, HTTP {} — {}", result.inputFile(),
				shortVersion(result.fileVersion()), result.outcome(), result.outcome().exitCode(),
				result.outcome().httpStatus(), result.outcome().description());
		return result;
	}

	private ImportOutcome launch(String inputFile, JobParameters params) {
		for (int attempt = 1;; attempt++) {
			RunningJobs.resetThread();
			try {
				if (!recoverInterrupted(inputFile, params)) {
					return ImportOutcome.IN_PROGRESS;
				}
				return outcomeOf(jobLauncher.run(importProductJob, params));
			}
			catch (JobInstanceAlreadyCompleteException e) {
				log.warn("Файл {} этой версии уже загружен успешно, повторная загрузка не нужна", inputFile);
				return ImportOutcome.ALREADY_LOADED;
			}
			catch (JobExecutionAlreadyRunningException e) {
				log.warn("Файл {} этой версии уже загружает другой запуск", inputFile);
				return ImportOutcome.IN_PROGRESS;
			}
			catch (JobRestartException e) {
				// Spring Batch отказывает, если UNKNOWN есть у любого запуска экземпляра. Такой статус мог появиться
				// после проверки: например, ожил процесс, у которого загрузку уже перехватили. Проверяем запуски заново.
				if (attempt >= props.launchAttempts()) {
					log.error("Запуск файла {} нельзя продолжить за {} попыток: {}", inputFile, attempt, e.getMessage());
					return ImportOutcome.INFRA_ERROR;
				}
				log.warn("Запуск файла {} нельзя продолжить: {}. Проверяю запуски заново, попытка {} из {}", inputFile,
						e.getMessage(), attempt, props.launchAttempts());
			}
			catch (JobParametersInvalidException e) {
				throw new IllegalStateException(e);
			}
			catch (DataAccessException | TransactionException e) {
				if (RunningJobs.startedInThread() || !isCreateConflict(e)) {
					log.error("Сбой БД при загрузке файла {}: {}", inputFile, firstLine(e));
					return ImportOutcome.INFRA_ERROR;
				}
				if (attempt >= props.launchAttempts()) {
					log.warn("Запуск файла {} не создан за {} попыток: {}", inputFile, attempt, firstLine(e));
					return ImportOutcome.LAUNCH_CONFLICT;
				}
				// SERIALIZABLE при создании запуска: из двух одновременных созданий одно получает 40001
				// или нарушение уникального ключа. Повторная попытка видит результат другого запуска.
				log.warn("Создание запуска файла {} пересеклось с параллельным запуском ({}), попытка {} из {}",
						inputFile, firstLine(e), attempt, props.launchAttempts());
				sleep(ThreadLocalRandom.current().nextLong(50, 250) * attempt);
			}
		}
	}

	/**
	 * Если запуск этой версии файла прерван жёстко (kill, OOM, падение БД), в JobRepository остаётся STARTED или
	 * UNKNOWN, и Spring Batch не даст продолжить экземпляр: он проверяет все запуски экземпляра, а не только последний.
	 * Поэтому проверяются все запуски. UNKNOWN — процесс уже закончил работу, но не смог записать итог. Так бывает
	 * и у старого запуска: если процесс завис, его загрузку перехватили, а потом он ожил, его коммит не проходит
	 * и он записывает своему запуску UNKNOWN. Прерванным считается запуск без фиксации чанков дольше staleAfter,
	 * если он не идёт в этом же процессе. Такие запуски и их шаги помечаются FAILED, после чего задание
	 * продолжается с последнего коммита. Позиция чтения фиксируется в той же транзакции, что и строки чанка,
	 * а запись — upsert, поэтому продолжение безопасно.
	 * @return false, если файл загружает живой запуск
	 */
	private boolean recoverInterrupted(String inputFile, JobParameters params) {
		JobInstance instance = jobRepository.getJobInstance(JOB_NAME, params);
		if (instance == null) {
			return true;
		}
		boolean live = false;
		for (JobExecution execution : jobRepository.findJobExecutions(instance)) {
			BatchStatus status = execution.getStatus();
			if (status == BatchStatus.UNKNOWN) {
				log.warn("Запуск {} файла {} закончился в состоянии UNKNOWN. Помечаю FAILED и продолжаю с последнего коммита",
						execution.getId(), inputFile);
				markFailed(execution, "итог запуска не записан (UNKNOWN)");
				continue;
			}
			if (!status.isRunning()) {
				continue;
			}
			if (runningJobs.isRunningHere(execution.getId())) {
				log.warn("Файл {} загружает запуск {} в этом же процессе", inputFile, execution.getId());
				live = true;
				continue;
			}
			Duration idle = Duration.between(lastProgress(execution), LocalDateTime.now());
			if (idle.compareTo(props.staleAfter()) < 0) {
				log.warn("Файл {} загружает запуск {}: последняя фиксация {} с назад, порог прерванного запуска {} с",
						inputFile, execution.getId(), idle.toSeconds(), props.staleAfter().toSeconds());
				live = true;
				continue;
			}
			log.warn("Запуск {} файла {} прерван: статус {}, фиксаций нет {} с при пороге {} с. "
					+ "Помечаю FAILED и продолжаю с последнего коммита", execution.getId(), inputFile, status,
					idle.toSeconds(), props.staleAfter().toSeconds());
			markFailed(execution, "процесс загрузки прерван: нет фиксаций дольше " + props.staleAfter().toSeconds() + " с");
		}
		return !live;
	}

	private static LocalDateTime lastProgress(JobExecution execution) {
		return Stream
			.concat(Stream.of(execution.getCreateTime(), execution.getStartTime(), execution.getLastUpdated()),
					execution.getStepExecutions().stream().map(StepExecution::getLastUpdated))
			.filter(Objects::nonNull)
			.max(LocalDateTime::compareTo)
			.orElse(LocalDateTime.MIN);
	}

	/** Время окончания, если оно уже записано (у UNKNOWN), не меняется: по нему видна длительность запуска. */
	private void markFailed(JobExecution execution, String reason) {
		LocalDateTime now = LocalDateTime.now();
		for (StepExecution step : execution.getStepExecutions()) {
			if (step.getStatus().isRunning() || step.getStatus() == BatchStatus.UNKNOWN) {
				step.setStatus(BatchStatus.FAILED);
				step.setExitStatus(ExitStatus.FAILED.addExitDescription(reason));
				if (step.getEndTime() == null) {
					step.setEndTime(now);
				}
				jobRepository.update(step);
			}
		}
		execution.setStatus(BatchStatus.FAILED);
		execution.setExitStatus(ExitStatus.FAILED.addExitDescription(reason));
		if (execution.getEndTime() == null) {
			execution.setEndTime(now);
		}
		jobRepository.update(execution);
	}

	private static ImportOutcome outcomeOf(JobExecution execution) {
		return switch (execution.getStatus()) {
			case COMPLETED -> ImportOutcome.COMPLETED;
			case STOPPED -> ImportOutcome.STOPPED;
			case FAILED -> execution.getAllFailureExceptions()
				.stream()
				.anyMatch(t -> hasCause(t, SkipLimitExceededException.class)) ? ImportOutcome.DATA_ERROR
						: ImportOutcome.INFRA_ERROR;
			default -> ImportOutcome.INFRA_ERROR;
		};
	}

	private static boolean isCreateConflict(Exception e) {
		if (e instanceof ConcurrencyFailureException || e instanceof DuplicateKeyException) {
			return true;
		}
		for (Throwable t = e; t != null && t.getCause() != t; t = t.getCause()) {
			if (t instanceof SQLException sql && ("40001".equals(sql.getSQLState()) || "23505".equals(sql.getSQLState()))) {
				return true;
			}
		}
		return false;
	}

	private static boolean hasCause(Throwable t, Class<? extends Throwable> type) {
		for (Throwable c = t; c != null; c = c.getCause() == c ? null : c.getCause()) {
			if (type.isInstance(c)) {
				return true;
			}
		}
		return false;
	}

	/** Исключение верхнего уровня и, если отличается, исходная причина: «SkipLimitExceededException: … ← NumberFormatException: …». */
	static String describe(Throwable t) {
		String top = t.getClass().getSimpleName() + ": " + String.valueOf(t.getMessage()).lines().findFirst().orElse("");
		String root = firstLine(t);
		return root.equals(top) ? top : top + " ← " + root;
	}

	static String firstLine(Throwable t) {
		Throwable root = t;
		while (root.getCause() != null && root.getCause() != root) {
			root = root.getCause();
		}
		String message = String.valueOf(root.getMessage());
		return root.getClass().getSimpleName() + ": " + message.lines().findFirst().orElse(message);
	}

	private static String shortVersion(String version) {
		return version == null ? "—" : version.substring(0, Math.min(version.length(), 19));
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
