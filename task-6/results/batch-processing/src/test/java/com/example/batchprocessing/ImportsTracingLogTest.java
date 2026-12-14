package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

import java.util.List;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;

import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.SpringBootConfiguration;
import org.springframework.boot.autoconfigure.EnableAutoConfiguration;
import org.springframework.boot.autoconfigure.jdbc.DataSourceAutoConfiguration;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.boot.test.autoconfigure.actuate.observability.AutoConfigureObservability;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.boot.test.web.client.TestRestTemplate;
import org.springframework.context.annotation.Import;
import org.springframework.http.HttpEntity;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.test.context.bean.override.mockito.MockitoBean;

/**
 * Задание 6: входящий заголовок traceparent продолжает трассу клиента, а строка лога в формате ECS содержит
 * trace.id клиента, свой span.id, url.path и http.request.method. Tomcat настоящий, логи — те же, что в сервисе
 * (logging.structured.format.console=ecs из application.properties). PostgreSQL не нужен: ImportService подменён.
 */
@ExtendWith(OutputCaptureExtension.class)
@SpringBootTest(classes = ImportsTracingLogTest.TestApp.class, webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
		properties = { "spring.main.web-application-type=servlet", "product-import.mode=service" })
// В тестах Spring Boot по умолчанию выключает трейсинг. Здесь он нужен настоящий: мост OpenTelemetry и W3C.
@AutoConfigureObservability(metrics = false)
class ImportsTracingLogTest {

	private static final String TRACE_ID = "4bf92f3577b34da6a3ce929d0e0e4736";

	private static final String CLIENT_SPAN_ID = "00f067aa0ba902b7";

	@SpringBootConfiguration
	@EnableAutoConfiguration(exclude = DataSourceAutoConfiguration.class)
	@EnableConfigurationProperties(ImportProperties.class)
	@Import({ ImportsController.class, RequestLogContextFilter.class })
	static class TestApp {

	}

	@MockitoBean
	ImportService importService;

	@Autowired
	TestRestTemplate rest;

	private final ObjectMapper json = new ObjectMapper();

	@Test
	void logLineCarriesClientTraceIdOwnSpanIdAndUri(CapturedOutput output) throws Exception {
		when(importService.importFile("file:/data/wh-01/2026-11-30_1.csv"))
			.thenReturn(new ImportService.Result(ImportOutcome.COMPLETED, "file:/data/wh-01/2026-11-30_1.csv", "sha256:ab"));

		ResponseEntity<JsonNode> response = post("{\"objectId\":\"wh-01/2026-11-30_1.csv\"}");

		assertThat(response.getStatusCode().value()).isEqualTo(200);
		assertThat(response.getBody().get("outcome").asText()).isEqualTo("COMPLETED");
		assertThat(response.getBody().get("traceId").asText()).isEqualTo(TRACE_ID);

		JsonNode line = logLine(output, "Запрос на загрузку файла wh-01/2026-11-30_1.csv");
		// Имена полей по ECS. Вложенные объекты url и http — от ключей MDC с точкой, trace.id и span.id — после
		// logging.structured.json.rename: Spring Boot пишет их одним ключом с точкой, Elasticsearch понимает оба вида.
		assertThat(line.get("trace.id").asText()).isEqualTo(TRACE_ID);
		assertThat(line.get("span.id").asText()).matches("[0-9a-f]{16}").isNotEqualTo(CLIENT_SPAN_ID);
		assertThat(line.at("/url/path").asText()).isEqualTo("/imports");
		assertThat(line.at("/http/request/method").asText()).isEqualTo("POST");
		assertThat(line.at("/log/level").asText()).isEqualTo("INFO");
		assertThat(line.at("/service/name").asText()).isEqualTo("batch-processing");
		assertThat(line.has("traceId")).isFalse();
	}

	@Test
	void outcomeMapsToApiStatusNotToPubSubStatus() {
		// Для Pub/Sub ошибка данных — 200 («не доставлять снова»), клиенту /imports — 422: файл не загружен.
		when(importService.importFile(anyString()))
			.thenReturn(new ImportService.Result(ImportOutcome.DATA_ERROR, "file:/data/wh-01/2026-12-02_2.csv", "sha256:cd"));

		ResponseEntity<JsonNode> response = post("{\"objectId\":\"wh-01/2026-12-02_2.csv\"}");

		assertThat(response.getStatusCode().value()).isEqualTo(422);
		assertThat(response.getBody().get("outcome").asText()).isEqualTo("DATA_ERROR");
	}

	@Test
	void objectIdOutsideBucketIsRejectedWithoutImport() {
		for (String body : List.of("{\"objectId\":\"../etc/passwd\"}", "{\"objectId\":\"/data/x.csv\"}", "{}",
				"{\"objectId\":\"%2e%2e/%2e%2e/tmp/wh-01/2026-11-30_1.csv\"}", "{\"objectId\":\"wh-01/../x\"}",
				"{\"objectId\":\"/abs\"}", "{\"objectId\":\"a\\\\b\"}")) {
			ResponseEntity<JsonNode> response = post(body);
			assertThat(response.getStatusCode().value()).as(body).isEqualTo(400);
			assertThat(response.getBody().get("outcome").asText()).as(body).isEqualTo("BAD_NAME");
		}
		verify(importService, never()).importFile(anyString());
	}

	@Test
	void pathParametersDoNotLeakIntoUrlPath(CapturedOutput output) throws Exception {
		// Параметры пути после «;» — тоже данные клиента: в url.path только путь, как и без строки запроса.
		when(importService.importFile("file:/data/wh-01/2026-12-01_1.csv")).thenReturn(
				new ImportService.Result(ImportOutcome.ALREADY_LOADED, "file:/data/wh-01/2026-12-01_1.csv", "sha256:ef"));

		ResponseEntity<JsonNode> response = post("/imports;token=secret", "{\"objectId\":\"wh-01/2026-12-01_1.csv\"}");

		assertThat(response.getStatusCode().value()).isEqualTo(200);
		JsonNode line = logLine(output, "Запрос на загрузку файла wh-01/2026-12-01_1.csv");
		assertThat(line.at("/url/path").asText()).isEqualTo("/imports");
		// Строки DEBUG Spring MVC пишут полный URI. В сервисе уровень INFO, а DEBUG Logstash ещё и отбрасывает (задание 5),
		// поэтому проверяем url.path во всех строках и текст строк INFO и выше.
		for (String text : output.getOut().lines().filter((l) -> l.startsWith("{")).toList()) {
			JsonNode l = json.readTree(text);
			if (l.has("url")) {
				assertThat(l.at("/url/path").asText()).as(text).isEqualTo("/imports");
			}
			if (!List.of("DEBUG", "TRACE").contains(l.at("/log/level").asText())) {
				assertThat(text).doesNotContain("secret");
			}
		}
	}

	private ResponseEntity<JsonNode> post(String body) {
		return post("/imports", body);
	}

	private ResponseEntity<JsonNode> post(String path, String body) {
		HttpHeaders headers = new HttpHeaders();
		headers.setContentType(MediaType.APPLICATION_JSON);
		headers.set("traceparent", "00-" + TRACE_ID + "-" + CLIENT_SPAN_ID + "-01");
		return rest.postForEntity(path, new HttpEntity<>(body, headers), JsonNode.class);
	}

	private JsonNode logLine(CapturedOutput output, String message) throws Exception {
		for (String text : output.getOut().lines().toList()) {
			if (text.startsWith("{") && text.contains(message)) {
				return json.readTree(text);
			}
		}
		throw new AssertionError("нет строки лога «" + message + "» в выводе:\n" + output.getOut());
	}

}
