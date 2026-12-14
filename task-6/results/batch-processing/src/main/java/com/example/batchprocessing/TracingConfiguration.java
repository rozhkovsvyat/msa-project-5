package com.example.batchprocessing;

import io.micrometer.tracing.exporter.SpanExportingPredicate;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

/**
 * Задание 6, ADR-008: какие спаны уходят в Jaeger. Спаны пишутся для всех запросов, а адрес приёмника задаёт
 * свойство management.otlp.tracing.endpoint (в compose — переменная MANAGEMENT_OTLP_TRACING_ENDPOINT).
 */
@Configuration(proxyBeanMethods = false)
public class TracingConfiguration {

	/**
	 * Проверка здоровья (/ready каждые 2 с) и сбор метрик (/actuator/prometheus каждые 15 с) — служебные запросы.
	 * Их трассы в Jaeger заслонили бы вызовы клиентов. Отсекается только отправка спанов: наблюдение остаётся,
	 * поэтому метрики http_server_requests этих путей и id в логе не меняются. Пути — те же, что убирают панели RED
	 * дашборда задания 5 ({@code uri!~"/actuator.*|/ready"}).
	 */
	@Bean
	SpanExportingPredicate noServiceEndpointSpans() {
		return span -> {
			String uri = span.getTags().get("uri");
			return uri == null || !(uri.startsWith("/actuator") || uri.equals("/ready"));
		};
	}

}
