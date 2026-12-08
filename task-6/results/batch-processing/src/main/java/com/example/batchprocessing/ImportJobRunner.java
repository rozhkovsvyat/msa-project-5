package com.example.batchprocessing;

import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.boot.ExitCodeGenerator;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;

/**
 * Режим cli: загрузить один файл при старте и завершиться с кодом выхода из ImportOutcome.
 * Так работает контейнер на файл: docker compose run в POC или Cloud Run job в облаке. Включается только явно —
 * профилем cli (application-cli.properties). По умолчанию сервис ничего не грузит при старте и ждёт POST /imports.
 */
@Component
@Order(1)
@ConditionalOnProperty(name = "product-import.mode", havingValue = "cli")
public class ImportJobRunner implements ApplicationRunner, ExitCodeGenerator {

	private static final Logger log = LoggerFactory.getLogger(ImportJobRunner.class);

	private final ImportService importService;

	private final ImportProperties props;

	private int exitCode;

	public ImportJobRunner(ImportService importService, ImportProperties props) {
		this.importService = importService;
		this.props = props;
	}

	@Override
	public void run(ApplicationArguments args) {
		List<String> fromArgs = args.getOptionValues(BatchConfiguration.INPUT_FILE);
		String inputFile = fromArgs != null && !fromArgs.isEmpty() ? fromArgs.get(0) : props.inputFile();
		try {
			exitCode = importService.importFile(inputFile).outcome().exitCode();
		}
		catch (RuntimeException e) {
			log.error("Загрузка файла {} не выполнена: {}", inputFile, ImportService.firstLine(e));
			exitCode = ImportOutcome.INFRA_ERROR.exitCode();
		}
	}

	@Override
	public int getExitCode() {
		return exitCode;
	}

}
