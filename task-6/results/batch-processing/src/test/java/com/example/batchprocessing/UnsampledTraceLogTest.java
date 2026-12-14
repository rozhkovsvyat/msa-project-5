package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.when;

import java.util.concurrent.atomic.AtomicReference;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import io.micrometer.tracing.Span;
import io.micrometer.tracing.Tracer;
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
 * Выборка 0 %: есть ли trace.id и span.id в логе у запроса, который не выбран для записи. Выборка решает, записывать
 * ли спан (и отправлять ли его в хранилище трасс), а id у спана есть всегда. Флаг 01 в traceparent клиента делает
 * спан выбранным при любой доле: выборка по умолчанию следует решению родителя (parent-based).
 */
@ExtendWith(OutputCaptureExtension.class)
@SpringBootTest(classes = UnsampledTraceLogTest.TestApp.class, webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
		properties = { "spring.main.web-application-type=servlet", "product-import.mode=service",
				"management.tracing.sampling.probability=0" })
@AutoConfigureObservability(metrics = false)
class UnsampledTraceLogTest {

	private static final String TRACE_ID = "4bf92f3577b34da6a3ce929d0e0e4736";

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

	@Autowired
	Tracer tracer;

	private final ObjectMapper json = new ObjectMapper();

	/** Выбран ли спан запроса — смотрим изнутри запроса, там же, где пишется лог. */
	private final AtomicReference<Boolean> sampled = new AtomicReference<>();

	@Test
	void withoutTraceparentRequestIsNotSampledButLogHasIds(CapturedOutput output) throws Exception {
		JsonNode line = call("wh-01/2026-12-01_1.csv", null, output);

		assertThat(sampled.get()).isFalse();
		assertThat(line.get("trace.id").asText()).matches("[0-9a-f]{32}");
		assertThat(line.get("span.id").asText()).matches("[0-9a-f]{16}");
	}

	@Test
	void clientFlag00IsNotSampledButLogHasClientTraceId(CapturedOutput output) throws Exception {
		JsonNode line = call("wh-01/2026-12-01_2.csv", "00-" + TRACE_ID + "-00f067aa0ba902b7-00", output);

		assertThat(sampled.get()).isFalse();
		assertThat(line.get("trace.id").asText()).isEqualTo(TRACE_ID);
	}

	@Test
	void clientFlag01IsSampledEvenAtZeroProbability(CapturedOutput output) throws Exception {
		JsonNode line = call("wh-01/2026-12-02_1.csv", "00-" + TRACE_ID + "-00f067aa0ba902b7-01", output);

		assertThat(sampled.get()).isTrue();
		assertThat(line.get("trace.id").asText()).isEqualTo(TRACE_ID);
	}

	private JsonNode call(String objectId, String traceparent, CapturedOutput output) throws Exception {
		when(importService.importFile(anyString())).thenAnswer((invocation) -> {
			Span span = tracer.currentSpan();
			sampled.set(span == null ? null : span.context().sampled());
			return new ImportService.Result(ImportOutcome.COMPLETED, invocation.getArgument(0), "sha256:ab");
		});
		HttpHeaders headers = new HttpHeaders();
		headers.setContentType(MediaType.APPLICATION_JSON);
		if (traceparent != null) {
			headers.set("traceparent", traceparent);
		}
		ResponseEntity<JsonNode> response = rest.postForEntity("/imports",
				new HttpEntity<>("{\"objectId\":\"" + objectId + "\"}", headers), JsonNode.class);
		assertThat(response.getStatusCode().value()).isEqualTo(200);

		String message = "Запрос на загрузку файла " + objectId;
		for (String text : output.getOut().lines().toList()) {
			if (text.startsWith("{") && text.contains(message)) {
				JsonNode line = json.readTree(text);
				assertThat(response.getBody().get("traceId").asText()).isEqualTo(line.get("trace.id").asText());
				return line;
			}
		}
		throw new AssertionError("нет строки лога «" + message + "» в выводе:\n" + output.getOut());
	}

}
