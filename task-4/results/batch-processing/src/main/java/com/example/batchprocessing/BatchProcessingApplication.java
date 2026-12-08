package com.example.batchprocessing;

import io.micrometer.core.instrument.Metrics;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.context.properties.ConfigurationPropertiesScan;
import org.springframework.context.ConfigurableApplicationContext;

@SpringBootApplication
@ConfigurationPropertiesScan
public class BatchProcessingApplication {

	public static void main(String[] args) {
		// Таймеры Spring Batch пишутся в глобальный реестр Micrometer; без реестра они не считаются.
		Metrics.addRegistry(new SimpleMeterRegistry());
		ConfigurableApplicationContext context;
		try {
			context = SpringApplication.run(BatchProcessingApplication.class, args);
		}
		catch (RuntimeException e) {
			// Приложение не стартовало (например, БД недоступна): это не ошибка данных, повтор имеет смысл.
			System.exit(ImportOutcome.INFRA_ERROR.exitCode());
			return;
		}
		if (context.getBean(ImportProperties.class).cliMode()) {
			System.exit(SpringApplication.exit(context));
		}
	}

}
