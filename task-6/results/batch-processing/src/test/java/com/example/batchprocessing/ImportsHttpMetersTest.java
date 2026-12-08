package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.when;

import java.util.List;

import org.junit.jupiter.api.Test;

import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.SpringBootConfiguration;
import org.springframework.boot.autoconfigure.EnableAutoConfiguration;
import org.springframework.boot.autoconfigure.jdbc.DataSourceAutoConfiguration;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.boot.test.autoconfigure.actuate.observability.AutoConfigureObservability;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.client.TestRestTemplate;
import org.springframework.context.annotation.Import;
import org.springframework.http.HttpEntity;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.test.context.bean.override.mockito.MockitoBean;

/**
 * Задание 6: ряды ответов POST /imports с ошибкой есть в /actuator/prometheus с нулём ещё до первого запроса,
 * и настоящий ответ Spring MVC с этим статусом считается в тот же ряд, а не в новый с другими тегами. Иначе первый
 * отказ после старта не увидела бы панель «Ошибки POST /imports» (rate() по одной точке ряда).
 */
@SpringBootTest(classes = ImportsHttpMetersTest.TestApp.class, webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
		properties = { "spring.main.web-application-type=servlet", "product-import.mode=service" })
// Реестр Prometheus — как на стенде: в тестах Spring Boot по умолчанию выключает экспорт метрик.
@AutoConfigureObservability(tracing = false)
class ImportsHttpMetersTest {

	@SpringBootConfiguration
	@EnableAutoConfiguration(exclude = DataSourceAutoConfiguration.class)
	@EnableConfigurationProperties(ImportProperties.class)
	@Import(ImportsController.class)
	static class TestApp {

	}

	@MockitoBean
	ImportService importService;

	@Autowired
	TestRestTemplate rest;

	@Test
	void errorSeriesStartAtZeroAndCountRealResponses() {
		String before = scrape();
		for (int status : List.of(400, 404, 409, 422, 503)) {
			assertThat(counts(before, status)).as("ряд %s до первого запроса", status).containsExactly(0.0);
		}

		when(importService.importFile(anyString()))
			.thenReturn(new ImportService.Result(ImportOutcome.DATA_ERROR, "file:/data/wh-01/2026-12-02_2.csv", "sha256:cd"));
		assertThat(post("{\"objectId\":\"wh-01/2026-12-02_2.csv\"}")).isEqualTo(422);
		assertThat(post("{\"objectId\":\"../etc/passwd\"}")).isEqualTo(400);

		String after = scrape();
		assertThat(counts(after, 422)).as("422 — в тот же ряд").containsExactly(1.0);
		assertThat(counts(after, 400)).as("400 — в тот же ряд").containsExactly(1.0);
		assertThat(counts(after, 503)).containsExactly(0.0);
	}

	private String scrape() {
		return rest.getForObject("/actuator/prometheus", String.class);
	}

	/** Значения всех рядов http_server_requests_seconds_count для POST /imports с этим статусом. */
	private static List<Double> counts(String scrape, int status) {
		return scrape.lines()
			.filter((line) -> line.startsWith("http_server_requests_seconds_count{"))
			.filter((line) -> line.contains("uri=\"/imports\"") && line.contains("status=\"" + status + "\""))
			.map((line) -> Double.parseDouble(line.substring(line.lastIndexOf(' ') + 1)))
			.toList();
	}

	private int post(String body) {
		HttpHeaders headers = new HttpHeaders();
		headers.setContentType(MediaType.APPLICATION_JSON);
		return rest.postForEntity("/imports", new HttpEntity<>(body, headers), String.class).getStatusCode().value();
	}

}
