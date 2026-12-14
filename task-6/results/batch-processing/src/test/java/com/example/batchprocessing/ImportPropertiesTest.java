package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Duration;
import java.time.ZoneId;
import java.util.Map;

import org.junit.jupiter.api.Test;

import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.boot.context.properties.source.MapConfigurationPropertySource;

/** Часовой пояс дат отчётов и срок хранения брошенных загрузок читаются из настроек так же, как в application.properties. */
class ImportPropertiesTest {

	private static ImportProperties bind(Map<String, String> values) {
		return new Binder(new MapConfigurationPropertySource(values)).bindOrCreate("product-import", ImportProperties.class);
	}

	@Test
	void defaultsAreMoscowAndSevenDays() {
		ImportProperties props = bind(Map.of());
		assertThat(props.timeZone()).isEqualTo(ZoneId.of("Europe/Moscow"));
		assertThat(props.stagingRetention()).isEqualTo(Duration.ofDays(7));
	}

	@Test
	void timeZoneAndRetentionFromProperties() {
		ImportProperties props = bind(
				Map.of("product-import.time-zone", "Asia/Vladivostok", "product-import.staging-retention", "3d"));
		assertThat(props.timeZone()).isEqualTo(ZoneId.of("Asia/Vladivostok"));
		assertThat(props.stagingRetention()).isEqualTo(Duration.ofDays(3));
	}

}
