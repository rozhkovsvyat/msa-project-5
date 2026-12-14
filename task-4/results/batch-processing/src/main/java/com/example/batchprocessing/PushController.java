package com.example.batchprocessing;

import java.util.Map;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

/**
 * Режим service: приём push-запросов Pub/Sub с уведомлением GCS о новом файле.
 * Загрузка идёт в потоке запроса, статус ответа подтверждает сообщение (200) или возвращает его в очередь.
 * В POC файлы лежат в каталоге product-import.bucket-location, версия файла — хэш содержимого.
 */
@RestController
@ConditionalOnProperty(name = "product-import.mode", havingValue = "service")
public class PushController {

	private static final Logger log = LoggerFactory.getLogger(PushController.class);

	private final ImportService importService;

	private final ImportProperties props;

	public PushController(ImportService importService, ImportProperties props) {
		this.importService = importService;
		this.props = props;
	}

	public record PushMessage(Map<String, String> attributes, String data, String messageId) {
	}

	public record PushRequest(PushMessage message, String subscription) {
	}

	@GetMapping("/ready")
	public String ready() {
		return "ok";
	}

	@PostMapping("/pubsub/push")
	public ResponseEntity<String> push(@RequestBody PushRequest request) {
		PushMessage message = request.message();
		String objectId = message == null || message.attributes() == null ? null : message.attributes().get("objectId");
		// Белый список и канонический путь внутри бакета (ObjectIds): закрывает и обход через %2e%2e.
		if (!ObjectIds.isValid(objectId, props.bucketLocation())) {
			// Ответ 400: Pub/Sub доставит сообщение ещё раз, после лимита доставок оно уйдёт в топик недоставленных сообщений.
			log.error("Сообщение {} без корректного objectId", message == null ? null : message.messageId());
			return ResponseEntity.badRequest().body("нет корректного objectId");
		}
		ImportService.Result result = importService.importFile(props.bucketLocation() + objectId);
		return ResponseEntity.status(result.outcome().httpStatus()).body(result.summary());
	}

}
