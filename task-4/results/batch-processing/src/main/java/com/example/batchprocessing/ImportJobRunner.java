package com.example.batchprocessing;

import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.BatchStatus;
import org.springframework.batch.core.Job;
import org.springframework.batch.core.JobExecution;
import org.springframework.batch.core.JobParameters;
import org.springframework.batch.core.JobParametersBuilder;
import org.springframework.batch.core.launch.JobLauncher;
import org.springframework.batch.core.repository.JobExecutionAlreadyRunningException;
import org.springframework.batch.core.repository.JobInstanceAlreadyCompleteException;
import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.boot.ExitCodeGenerator;
import org.springframework.stereotype.Component;

/**
 * Запускает importProductJob при старте приложения для одного файла.
 * Параметр inputFile идентифицирующий: тот же файл после сбоя продолжается с последнего коммита,
 * а после успешной загрузки повторно не загружается.
 */
@Component
public class ImportJobRunner implements ApplicationRunner, ExitCodeGenerator {

	private static final Logger log = LoggerFactory.getLogger(ImportJobRunner.class);

	private final JobLauncher jobLauncher;

	private final Job importProductJob;

	private final ImportProperties props;

	private int exitCode;

	public ImportJobRunner(JobLauncher jobLauncher, Job importProductJob, ImportProperties props) {
		this.jobLauncher = jobLauncher;
		this.importProductJob = importProductJob;
		this.props = props;
	}

	@Override
	public void run(ApplicationArguments args) throws Exception {
		List<String> fromArgs = args.getOptionValues(BatchConfiguration.INPUT_FILE);
		String inputFile = fromArgs != null && !fromArgs.isEmpty() ? fromArgs.get(0) : props.inputFile();

		JobParameters parameters = new JobParametersBuilder()
			.addString(BatchConfiguration.INPUT_FILE, inputFile, true)
			.toJobParameters();
		try {
			JobExecution execution = jobLauncher.run(importProductJob, parameters);
			exitCode = execution.getStatus() == BatchStatus.COMPLETED ? 0 : 1;
		}
		catch (JobInstanceAlreadyCompleteException e) {
			log.warn("Файл {} уже загружен успешно, повторная загрузка не нужна", inputFile);
			exitCode = 0;
		}
		catch (JobExecutionAlreadyRunningException e) {
			log.error("Файл {} уже загружается другим запуском", inputFile);
			exitCode = 2;
		}
	}

	@Override
	public int getExitCode() {
		return exitCode;
	}

}
