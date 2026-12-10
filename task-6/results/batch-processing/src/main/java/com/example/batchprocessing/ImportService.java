package com.example.batchprocessing;

import static com.example.batchprocessing.BatchConfiguration.FILE_VERSION;
import static com.example.batchprocessing.BatchConfiguration.INPUT_FILE;
import static com.example.batchprocessing.BatchConfiguration.JOB_NAME;
import static com.example.batchprocessing.BatchConfiguration.REPORT_DATE;
import static com.example.batchprocessing.BatchConfiguration.SHIFT;
import static com.example.batchprocessing.BatchConfiguration.WAREHOUSE;

import java.io.IOException;
import java.sql.SQLException;
import java.time.Clock;
import java.time.Duration;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.Objects;
import java.util.concurrent.ThreadLocalRandom;
import java.util.stream.Stream;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.slf4j.MDC;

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
import org.springframework.batch.item.ExecutionContext;
import org.springframework.core.io.Resource;
import org.springframework.core.io.ResourceLoader;
import org.springframework.dao.ConcurrencyFailureException;
import org.springframework.dao.DataAccessException;
import org.springframework.dao.DuplicateKeyException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.TransactionException;

/**
 * Загрузка одного файла: склад, дата и смена из пути, проверка даты, версия файла, продолжение прерванного запуска,
 * запуск задания и итог.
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

	/** Часы в часовом поясе компании: по ним проверяется, что дата отчёта не позже сегодняшней. */
	private final Clock clock;

	private final ImportMetrics metrics;

	public ImportService(JobLauncher jobLauncher, Job importProductJob, JobRepository jobRepository,
			ResourceLoader resourceLoader, ImportProperties props, RunningJobs runningJobs, ImportMetrics metrics) {
		this.jobLauncher = jobLauncher;
		this.importProductJob = importProductJob;
		this.jobRepository = jobRepository;
		this.resourceLoader = resourceLoader;
		this.props = props;
		this.runningJobs = runningJobs;
		this.clock = Clock.system(props.timeZone());
		this.metrics = metrics;
	}

	/**
	 * Ключи MDC на время загрузки файла: попадают в каждую строку лога этой загрузки, включая строки Spring Batch
	 * и шагов, — в Kibana по ним фильтруются все строки одного файла или склада (ADR-007).
	 */
	static final String MDC_FILE = "import.file";

	static final String MDC_WAREHOUSE = "import.warehouse";

	static final String MDC_REPORT_DATE = "import.report_date";

	static final String MDC_SHIFT = "import.shift";

	/** @param detail сколько строк применено к остаткам и сколько нет, потому что в остатках отчёт новее */
	public record Result(ImportOutcome outcome, String inputFile, String fileVersion, String detail) {

		Result(ImportOutcome outcome, String inputFile, String fileVersion) {
			this(outcome, inputFile, fileVersion, null);
		}

		public String summary() {
			return outcome + ": " + inputFile + " — " + outcome.description() + (detail == null ? "" : " (" + detail + ")");
		}

	}

	public Result importFile(String inputFile) {
		MDC.put(MDC_FILE, inputFile);
		try {
			return importWithMdc(inputFile);
		}
		finally {
			MDC.remove(MDC_FILE);
			MDC.remove(MDC_WAREHOUSE);
			MDC.remove(MDC_REPORT_DATE);
			MDC.remove(MDC_SHIFT);
		}
	}

	private Result importWithMdc(String inputFile) {
		if (!runningJobs.tryEnter()) {
			log.warn("Приложение останавливается, загрузку файла {} не начинаю", inputFile);
			return finish(new Result(ImportOutcome.SHUTTING_DOWN, inputFile, null));
		}
		try {
			if (!insideBucket(inputFile)) {
				log.error("Путь {} содержит недопустимые символы или выходит за пределы бакета {}: загрузку не начинаю",
						inputFile, props.bucketLocation());
				return finish(new Result(ImportOutcome.BAD_NAME, inputFile, null));
			}
			ReportName report = ReportName.parse(inputFile, props.bucketLocation()).orElse(null);
			if (report == null) {
				log.error("Имя файла {} не по соглашению {}: склад, дату и смену взять неоткуда", inputFile,
						ReportName.CONVENTION);
				return finish(new Result(ImportOutcome.BAD_NAME, inputFile, null));
			}
			MDC.put(MDC_WAREHOUSE, report.warehouse());
			MDC.put(MDC_REPORT_DATE, report.reportDate().toString());
			MDC.put(MDC_SHIFT, String.valueOf(report.shift()));
			if (report.fromFuture(clock)) {
				log.error("Дата отчёта {} в пути {} позже сегодняшней ({}, часовой пояс {}): отчёт за день, который ещё не наступил, не загружаю",
						report.reportDate(), inputFile, LocalDate.now(clock), clock.getZone());
				return finish(new Result(ImportOutcome.FUTURE_DATE, inputFile, null));
			}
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
			// Экземпляр задания — путь и версия. Склад, дата и смена выводятся из пути и экземпляр не меняют.
			JobParameters params = new JobParametersBuilder().addString(INPUT_FILE, inputFile, true)
				.addString(FILE_VERSION, version, true)
				.addString(WAREHOUSE, report.warehouse(), false)
				.addString(REPORT_DATE, report.reportDate().toString(), false)
				.addLong(SHIFT, (long) report.shift(), false)
				.toJobParameters();
			log.info("Файл {}: {}, версия {}", inputFile, report, shortVersion(version));
			Launch launch = launch(inputFile, params);
			return finish(new Result(launch.outcome(), inputFile, version, launch.detail()));
		}
		catch (RuntimeException e) {
			// Неожиданная ошибка (не БД и не транзакция — их разбирает launch) не должна пройти мимо итога: без этого
			// не было бы ни строки итога, ни import_outcomes_total, и тревога ImportJobFailed промолчала бы. INFRA_ERROR —
			// ответ 503, Pub/Sub повторит доставку.
			log.error("Неожиданная ошибка при загрузке файла {}", inputFile, e);
			return finish(new Result(ImportOutcome.INFRA_ERROR, inputFile, null));
		}
		finally {
			runningJobs.leave();
		}
	}

	/**
	 * Путь внутри бакета (push-запрос и режим cli) проверяется так же, как objectId: белый список и канонический путь.
	 * Путь вне бакета в режиме cli — явная настройка оператора запуска (аргумент Cloud Run job), его не проверяем.
	 */
	private boolean insideBucket(String inputFile) {
		String bucket = props.bucketLocation();
		if (inputFile == null || bucket == null || bucket.isEmpty() || !inputFile.startsWith(bucket)) {
			return true;
		}
		return ObjectIds.isValid(inputFile.substring(bucket.length()), bucket);
	}

	/**
	 * Строка итога — главная строка лога для поиска: исход ещё и отдельным полем import.outcome (пара ключ-значение
	 * SLF4J, в JSON ECS она выходит полем). По нему в Kibana строится разбивка по исходам.
	 */
	private Result finish(Result result) {
		metrics.outcome(result.outcome());
		log.atInfo()
			.setMessage("Итог по файлу {} (версия {}): {}, код выхода {}, HTTP для Pub/Sub {}, для POST /imports {} — {}{}")
			.addArgument(result.inputFile())
			.addArgument(shortVersion(result.fileVersion()))
			.addArgument(result.outcome())
			.addArgument(result.outcome().exitCode())
			.addArgument(result.outcome().httpStatus())
			.addArgument(result.outcome().apiStatus())
			.addArgument(result.outcome().description())
			.addArgument(result.detail() == null ? "" : " (" + result.detail() + ")")
			.addKeyValue("import.outcome", result.outcome().name())
			.addKeyValue("import.http_status", result.outcome().httpStatus())
			.addKeyValue("import.api_status", result.outcome().apiStatus())
			.log();
		return result;
	}

	private record Launch(ImportOutcome outcome, String detail) {

		Launch(ImportOutcome outcome) {
			this(outcome, null);
		}

	}

	private Launch launch(String inputFile, JobParameters params) {
		for (int attempt = 1;; attempt++) {
			RunningJobs.resetThread();
			try {
				if (!recoverInterrupted(inputFile, params)) {
					return new Launch(ImportOutcome.IN_PROGRESS);
				}
				JobExecution execution = jobLauncher.run(importProductJob, params);
				recordApplied(execution, params.getString(WAREHOUSE));
				return new Launch(outcomeOf(execution), detailOf(execution));
			}
			catch (JobInstanceAlreadyCompleteException e) {
				log.warn("Файл {} этой версии уже загружен успешно, повторная загрузка не нужна", inputFile);
				return new Launch(ImportOutcome.ALREADY_LOADED);
			}
			catch (JobExecutionAlreadyRunningException e) {
				log.warn("Файл {} этой версии уже загружает другой запуск", inputFile);
				return new Launch(ImportOutcome.IN_PROGRESS);
			}
			catch (JobRestartException e) {
				// Spring Batch отказывает, если UNKNOWN есть у любого запуска экземпляра. Такой статус мог появиться
				// после проверки: например, ожил процесс, у которого загрузку уже перехватили. Проверяем запуски заново.
				if (attempt >= props.launchAttempts()) {
					log.error("Запуск файла {} нельзя продолжить за {} попыток: {}", inputFile, attempt, e.getMessage());
					return new Launch(ImportOutcome.INFRA_ERROR);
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
					return new Launch(ImportOutcome.INFRA_ERROR);
				}
				if (attempt >= props.launchAttempts()) {
					log.warn("Запуск файла {} не создан за {} попыток: {}", inputFile, attempt, firstLine(e));
					return new Launch(ImportOutcome.LAUNCH_CONFLICT);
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
	 * продолжается с последнего коммита. Позиция чтения фиксируется в той же транзакции, что и строки чанка
	 * в промежуточной таблице, а запись туда — upsert, поэтому продолжение безопасно. Если прерван шаг применения,
	 * продолжение повторяет только его.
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

	/**
	 * Метрики применённого отчёта: строки, прочитанные в этом запуске, строки, изменившие остатки, и время последнего
	 * успеха склада. Прочитанные строки — того же запуска, что и длительность в таймере spring.batch.job: по их отношению
	 * считается среднее время на 2 000 строк.
	 */
	private void recordApplied(JobExecution execution, String warehouse) {
		ExecutionContext context = execution.getExecutionContext();
		if (execution.getStatus() == BatchStatus.COMPLETED && context.containsKey(ApplyReportTasklet.APPLIED)) {
			long read = execution.getStepExecutions()
				.stream()
				.filter(step -> "loadStep".equals(step.getStepName()))
				.mapToLong(StepExecution::getReadCount)
				.sum();
			metrics.applied(warehouse, read, context.getLong(ApplyReportTasklet.APPLIED));
		}
	}

	/** Для применённого отчёта — сколько строк изменило остатки и сколько нет, потому что в остатках отчёт новее. */
	private static String detailOf(JobExecution execution) {
		ExecutionContext context = execution.getExecutionContext();
		if (execution.getStatus() != BatchStatus.COMPLETED || !context.containsKey(ApplyReportTasklet.APPLIED)) {
			return null;
		}
		return "применено строк " + context.getLong(ApplyReportTasklet.APPLIED) + ", не применено — в остатках отчёт новее: "
				+ context.getLong(ApplyReportTasklet.NOT_NEWER);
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
