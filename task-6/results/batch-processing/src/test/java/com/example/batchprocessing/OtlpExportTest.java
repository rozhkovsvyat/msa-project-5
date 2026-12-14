package com.example.batchprocessing;

import static java.nio.charset.StandardCharsets.UTF_8;
import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.when;

import java.io.ByteArrayOutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.util.HexFormat;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;

import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterAll;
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
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.context.bean.override.mockito.MockitoBean;

/**
 * Задание 6, ADR-008: спаны сервиса уходят в Jaeger по OTLP HTTP. Вместо Jaeger — HTTP-сервер в тесте на том же
 * пути /v1/traces. Свойства — как на стенде: зависимость opentelemetry-exporter-otlp и management.otlp.tracing.endpoint.
 * Проверяется, что спан запроса POST /imports дошёл с trace id клиента и его span id в роли родителя (так в Jaeger
 * спан сервиса встаёт под спан клиента), а спаны служебных путей (/actuator/...) не отправляются.
 */
@SpringBootTest(classes = OtlpExportTest.TestApp.class, webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
		properties = { "spring.main.web-application-type=servlet", "product-import.mode=service",
				// На стенде пачка спанов уходит раз в 5 с; в тесте ждать незачем.
				"management.tracing.opentelemetry.export.schedule-delay=100ms" })
@AutoConfigureObservability(metrics = false)
class OtlpExportTest {

	private static final String TRACE_ID = "0af7651916cd43dd8448eb211c80319c";

	private static final String CLIENT_SPAN_ID = "b7ad6b7169203331";

	private static final List<byte[]> bodies = new CopyOnWriteArrayList<>();

	private static final List<String> contentTypes = new CopyOnWriteArrayList<>();

	private static final HttpServer collector = startCollector();

	@SpringBootConfiguration
	@EnableAutoConfiguration(exclude = DataSourceAutoConfiguration.class)
	@EnableConfigurationProperties(ImportProperties.class)
	@Import({ ImportsController.class, RequestLogContextFilter.class, TracingConfiguration.class })
	static class TestApp {

	}

	@MockitoBean
	ImportService importService;

	@Autowired
	TestRestTemplate rest;

	@DynamicPropertySource
	static void collectorEndpoint(DynamicPropertyRegistry registry) {
		registry.add("management.otlp.tracing.endpoint",
				() -> "http://127.0.0.1:" + collector.getAddress().getPort() + "/v1/traces");
	}

	@AfterAll
	static void stopCollector() {
		collector.stop(0);
	}

	@Test
	void importsSpanGoesToCollectorUnderClientSpanAndServiceEndpointsDoNot() throws Exception {
		rest.getForEntity("/actuator/health", String.class);
		when(importService.importFile(anyString()))
			.thenReturn(new ImportService.Result(ImportOutcome.COMPLETED, "file:/data/wh-01/2026-11-30_1.csv", "sha256:ab"));
		HttpHeaders headers = new HttpHeaders();
		headers.setContentType(MediaType.APPLICATION_JSON);
		headers.set("traceparent", "00-" + TRACE_ID + "-" + CLIENT_SPAN_ID + "-01");
		rest.postForEntity("/imports", new HttpEntity<>("{\"objectId\":\"wh-01/2026-11-30_1.csv\"}", headers), String.class);

		long deadline = System.currentTimeMillis() + 15_000;
		while (!contains(all(), "/imports".getBytes(UTF_8)) && System.currentTimeMillis() < deadline) {
			Thread.sleep(100);
		}
		byte[] exported = all();
		// OTLP protobuf: trace id и span id — сырые байты, имена и атрибуты — UTF-8.
		assertThat(contains(exported, "/imports".getBytes(UTF_8))).as("спан POST /imports отправлен").isTrue();
		assertThat(contains(exported, HexFormat.of().parseHex(TRACE_ID))).as("trace id клиента").isTrue();
		assertThat(contains(exported, HexFormat.of().parseHex(CLIENT_SPAN_ID))).as("родитель — спан клиента").isTrue();
		assertThat(contains(exported, "batch-processing".getBytes(UTF_8))).as("service.name").isTrue();
		assertThat(contains(exported, "/actuator".getBytes(UTF_8))).as("спаны /actuator не отправляются").isFalse();
		assertThat(contentTypes).isNotEmpty().allMatch("application/x-protobuf"::equals);
	}

	private static HttpServer startCollector() {
		try {
			HttpServer server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
			server.createContext("/v1/traces", (exchange) -> {
				bodies.add(exchange.getRequestBody().readAllBytes());
				contentTypes.add(exchange.getRequestHeaders().getFirst("Content-Type"));
				exchange.sendResponseHeaders(200, -1);
				exchange.close();
			});
			server.start();
			return server;
		}
		catch (Exception e) {
			throw new IllegalStateException(e);
		}
	}

	private static byte[] all() {
		ByteArrayOutputStream out = new ByteArrayOutputStream();
		bodies.forEach(out::writeBytes);
		return out.toByteArray();
	}

	private static boolean contains(byte[] data, byte[] part) {
		outer: for (int i = 0; i + part.length <= data.length; i++) {
			for (int j = 0; j < part.length; j++) {
				if (data[i + j] != part[j]) {
					continue outer;
				}
			}
			return true;
		}
		return false;
	}

}
