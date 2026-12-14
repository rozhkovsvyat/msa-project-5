package com.example.batchprocessing;

import java.util.Arrays;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.tracing.Span;
import io.micrometer.tracing.Tracer;

import org.springframework.beans.factory.ObjectProvider;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

/**
 * Задание 6: запуск загрузки по HTTP-запросу клиента, а не при старте приложения (режим service — по умолчанию).
 * Запрос синхронный: задание идёт в потоке запроса, ответ — итог загрузки. Поэтому trace id запроса (из заголовка
 * traceparent клиента) сам оказывается в каждой строке лога задания и его шагов. Push-подписка Pub/Sub по-прежнему
 * ходит на /pubsub/push: там другой конверт запроса и другой смысл статусов (ImportOutcome#httpStatus).
 */
@RestController
@ConditionalOnProperty(name = "product-import.mode", havingValue = "service", matchIfMissing = true)
public class ImportsController {

	private static final Logger log = LoggerFactory.getLogger(ImportsController.class);

	private final ImportService importService;

	private final ImportProperties props;

	private final ObjectProvider<Tracer> tracer;

	public ImportsController(ImportService importService, ImportProperties props, ObjectProvider<Tracer> tracer,
			ObjectProvider<MeterRegistry> registry) {
		this.importService = importService;
		this.props = props;
		this.tracer = tracer;
		// Ряды ответов с ошибкой — с нулём с самого старта: 400, 404, 409, 422 и 503 (ImportOutcome#apiStatus).
		registry.ifAvailable((meters) -> Arrays.stream(ImportOutcome.values())
			.mapToInt(ImportOutcome::apiStatus)
			.filter((status) -> status >= 400)
			.distinct()
			.forEach((status) -> ImportMetrics.importsHttpTimer(meters, status)));
	}

	/** @param objectId путь файла внутри бакета: {@code <склад>/<ГГГГ-ММ-ДД>_<смена>.csv} */
	public record ImportRequest(String objectId) {
	}

	/**
	 * Итог для клиента. traceId — тот же, что в логах сервиса: по нему клиент и человек находят записи в Kibana.
	 */
	public record ImportResponse(String outcome, String objectId, String fileVersion, String description, String detail,
			String traceId) {
	}

	@PostMapping("/imports")
	public ResponseEntity<ImportResponse> importFile(@RequestBody(required = false) ImportRequest request) {
		String objectId = request == null ? null : request.objectId();
		if (!ObjectIds.isValid(objectId, props.bucketLocation())) {
			log.error("Запрос на загрузку без корректного objectId: {}", objectId);
			return ResponseEntity.badRequest()
				.body(new ImportResponse(ImportOutcome.BAD_NAME.name(), objectId, null,
						"нужен objectId — путь файла внутри бакета: латинские буквы, цифры, «.», «_», «-» и «/», загрузка не начата", null,
						traceId()));
		}
		log.info("Запрос на загрузку файла {}", objectId);
		ImportService.Result result = importService.importFile(props.bucketLocation() + objectId);
		ImportOutcome outcome = result.outcome();
		return ResponseEntity.status(outcome.apiStatus())
			.body(new ImportResponse(outcome.name(), objectId, result.fileVersion(), outcome.description(), result.detail(),
					traceId()));
	}

	private String traceId() {
		Tracer current = tracer.getIfAvailable();
		Span span = current == null ? null : current.currentSpan();
		return span == null ? null : span.context().traceId();
	}

}
