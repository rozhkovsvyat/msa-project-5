package com.example.batchprocessing;

import java.time.Clock;
import java.util.EnumMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;

import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.stereotype.Component;

/**
 * Свои метрики загрузки — то, чего нет в таймерах Spring Batch (обоснование — METRICS.md):
 * <ul>
 * <li>{@code import_outcomes_total{outcome}} — итоги файлов по исходу ImportOutcome. Все значения создаются при старте
 * с нулём: иначе ряд ошибки появился бы сразу со значением 1, и increase() в тревоге ImportJobFailed дал бы 0.</li>
 * <li>{@code import_rows_read_total} — строки, прочитанные успешными загрузками. Вместе с суммой длительности задания
 * даёт среднее время на 2 000 строк — требование Н1, по нему считается тревога ImportJobSlow.</li>
 * <li>{@code import_rows_applied_total} — строки, которые изменили остатки.</li>
 * <li>{@code import_rejected_lines_total} — отклонённые строки (каждое отклонение; после перезапуска загрузки та же
 * строка может быть отклонена ещё раз).</li>
 * <li>{@code import_last_success_timestamp_seconds{warehouse}} — время последней успешной загрузки склада. Складов
 * десятки, поэтому лейбл допустим; путь файла и id запуска в лейблы не идут.</li>
 * <li>Ряды таймеров Spring Batch {@code spring_batch_job_seconds{spring_batch_job_status}} и
 * {@code spring_batch_step_seconds{spring_batch_step_name, spring_batch_step_status}} для успешных и упавших заданий
 * и шагов создаются при старте с нулём — по той же причине, что и исходы (см. {@link #jobTimer}, {@link #stepTimer}).</li>
 * </ul>
 */
@Component
public class ImportMetrics {

	/** Статусы заданий и шагов, для которых ряд таймера Spring Batch создаётся при старте: успех — для ImportJobSlow, сбой — для дашборда. */
	static final List<String> JOB_TIMER_STATUSES = List.of("COMPLETED", "FAILED");

	/** Шаги задания (BatchConfiguration): ряды их таймеров нужны панели «Среднее время шагов» с первого задания. */
	static final List<String> STEP_NAMES = List.of("loadStep", "applyStep");

	private final MeterRegistry registry;

	private final Clock clock;

	private final Map<ImportOutcome, Counter> outcomes = new EnumMap<>(ImportOutcome.class);

	private final Counter rowsRead;

	private final Counter rowsApplied;

	private final Counter rejectedLines;

	private final Map<String, AtomicLong> lastSuccess = new ConcurrentHashMap<>();

	@Autowired
	public ImportMetrics(MeterRegistry registry) {
		this(registry, Clock.systemUTC());
	}

	ImportMetrics(MeterRegistry registry, Clock clock) {
		this.registry = registry;
		this.clock = clock;
		for (ImportOutcome outcome : ImportOutcome.values()) {
			this.outcomes.put(outcome, Counter.builder("import.outcomes")
				.description("Итоги загрузки файлов по исходу")
				.tag("outcome", outcome.name())
				.register(registry));
		}
		this.rowsRead = Counter.builder("import.rows.read")
			.description("Строки, прочитанные успешными загрузками")
			.register(registry);
		this.rowsApplied = Counter.builder("import.rows.applied")
			.description("Строки отчётов, которые изменили остатки")
			.register(registry);
		this.rejectedLines = Counter.builder("import.rejected.lines")
			.description("Отклонённые строки отчётов: ошибка формата или проверки")
			.register(registry);
		for (String status : JOB_TIMER_STATUSES) {
			jobTimer(registry, status);
			for (String step : STEP_NAMES) {
				stepTimer(registry, step, status);
			}
		}
	}

	/**
	 * Заранее создаёт с нулём ряд таймера задания, который Spring Batch пишет по окончании задания. Без этого ряд
	 * {@code spring_batch_job_seconds_sum{spring_batch_job_status="COMPLETED"}} появлялся бы только с первым
	 * заданием после старта и сразу с его длительностью — increase() в тревоге ImportJobSlow такое задание не увидел
	 * бы. Имя и теги — как у Spring Batch (наблюдение {@code spring.batch.job}, теги BatchJobObservation) и Micrometer
	 * (тег {@code error} = {@code none}); Spring Batch находит этот таймер по тому же имени и тегам и пишет в него же.
	 */
	static Timer jobTimer(MeterRegistry registry, String status) {
		return Timer.builder("spring.batch.job")
			.tag("spring.batch.job.name", BatchConfiguration.JOB_NAME)
			.tag("spring.batch.job.status", status)
			.tag("error", "none")
			.register(registry);
	}

	/**
	 * То же для шага: без этого первый шаг после старта появлялся бы в {@code spring_batch_step_seconds} сразу
	 * со своей длительностью, и rate() на дашборде его не видел бы. Теги — как у DefaultBatchStepObservationConvention
	 * Spring Batch 5.2: имя шага, имя задания, код ExitStatus шага; плюс {@code error} = {@code none} от Micrometer.
	 */
	static Timer stepTimer(MeterRegistry registry, String step, String status) {
		return Timer.builder("spring.batch.step")
			.tag("spring.batch.step.name", step)
			.tag("spring.batch.step.job.name", BatchConfiguration.JOB_NAME)
			.tag("spring.batch.step.status", status)
			.tag("error", "none")
			.register(registry);
	}

	/**
	 * Задание 6: ряд {@code http_server_requests_seconds_count} для ответа POST /imports с ошибкой — заранее, с нулём.
	 * Ряд с новым статусом появляется только с первым таким ответом и сразу с единицей, а rate() на панели «Errors —
	 * ответы POST /imports с ошибкой» видит рост только между двумя точками ряда: первый отказ после старта на панели
	 * бы не появился.
	 * Имя и теги — как у Spring MVC (DefaultServerRequestObservationConvention: метод, путь, статус, исход, исключение)
	 * и Micrometer (тег {@code error} = {@code none}). Ответ с этим статусом попадает в тот же ряд (ImportsHttpMetersTest).
	 */
	static Timer importsHttpTimer(MeterRegistry registry, int status) {
		return Timer.builder("http.server.requests")
			.tag("method", "POST")
			.tag("uri", "/imports")
			.tag("status", Integer.toString(status))
			.tag("outcome", status >= 500 ? "SERVER_ERROR" : "CLIENT_ERROR")
			.tag("exception", "none")
			.tag("error", "none")
			.register(registry);
	}

	public void outcome(ImportOutcome outcome) {
		this.outcomes.get(outcome).increment();
	}

	/** Отчёт склада применён к остаткам: прочитанные и применённые строки, время последнего успеха склада. */
	public void applied(String warehouse, long rowsRead, long rowsApplied) {
		this.rowsRead.increment(rowsRead);
		this.rowsApplied.increment(rowsApplied);
		this.lastSuccess.computeIfAbsent(warehouse, this::registerLastSuccess).set(this.clock.millis() / 1000);
	}

	public void rejectedLine() {
		this.rejectedLines.increment();
	}

	private AtomicLong registerLastSuccess(String warehouse) {
		AtomicLong value = new AtomicLong();
		Gauge.builder("import.last.success.timestamp", value, AtomicLong::get)
			.description("Время последней успешной загрузки отчёта склада, Unix-время")
			.baseUnit("seconds")
			.tag("warehouse", warehouse)
			.register(this.registry);
		return value;
	}

}
