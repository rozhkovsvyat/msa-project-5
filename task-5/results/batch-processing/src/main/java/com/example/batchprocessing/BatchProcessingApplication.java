package com.example.batchprocessing;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.context.properties.ConfigurationPropertiesScan;
import org.springframework.context.ConfigurableApplicationContext;

/**
 * Реестр метрик создаёт Spring Boot Actuator (Prometheus) и сам добавляет его в глобальный реестр Micrometer,
 * куда Spring Batch пишет свои таймеры. В задании 4 для этого вручную подключался SimpleMeterRegistry.
 */
@SpringBootApplication
@ConfigurationPropertiesScan
public class BatchProcessingApplication {

	public static void main(String[] args) {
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
