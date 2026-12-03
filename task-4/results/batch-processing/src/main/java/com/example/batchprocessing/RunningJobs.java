package com.example.batchprocessing;

import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.JobExecution;
import org.springframework.batch.core.JobExecutionListener;
import org.springframework.batch.core.launch.JobOperator;
import org.springframework.context.SmartLifecycle;
import org.springframework.stereotype.Component;

/**
 * Помнит идущие в этом процессе загрузки и останавливает их при остановке приложения (SIGTERM).
 * JobOperator.stop переводит запуск в STOPPING, шаг замечает это на границе чанка и завершается со статусом STOPPED.
 * Такой запуск перезапускается с последнего коммита без ожидания порога staleAfter.
 * Фаза Integer.MAX_VALUE: бин останавливается раньше веб-сервера и пула соединений.
 */
@Component
public class RunningJobs implements JobExecutionListener, SmartLifecycle {

	private static final Logger log = LoggerFactory.getLogger(RunningJobs.class);

	/** Запуск, созданный в текущем потоке: по нему ImportService отличает конфликт создания от сбоя внутри загрузки. */
	private static final ThreadLocal<Long> STARTED_IN_THREAD = new ThreadLocal<>();

	private final Set<Long> running = ConcurrentHashMap.newKeySet();

	private final JobOperator jobOperator;

	private final ImportProperties props;

	private volatile boolean active;

	public RunningJobs(JobOperator jobOperator, ImportProperties props) {
		this.jobOperator = jobOperator;
		this.props = props;
	}

	static void resetThread() {
		STARTED_IN_THREAD.remove();
	}

	static boolean startedInThread() {
		return STARTED_IN_THREAD.get() != null;
	}

	@Override
	public void beforeJob(JobExecution jobExecution) {
		running.add(jobExecution.getId());
		STARTED_IN_THREAD.set(jobExecution.getId());
	}

	@Override
	public void afterJob(JobExecution jobExecution) {
		running.remove(jobExecution.getId());
	}

	@Override
	public void start() {
		active = true;
	}

	@Override
	public void stop() {
		active = false;
		if (running.isEmpty()) {
			return;
		}
		log.warn("Остановка приложения: загрузок в работе {}, останавливаю их на границе чанка", running.size());
		for (Long id : running) {
			try {
				jobOperator.stop(id);
			}
			catch (Exception e) {
				log.warn("Не удалось остановить запуск {}: {}", id, e.toString());
			}
		}
		long deadline = System.nanoTime() + props.shutdownWait().toNanos();
		while (!running.isEmpty() && System.nanoTime() < deadline) {
			try {
				Thread.sleep(100);
			}
			catch (InterruptedException e) {
				Thread.currentThread().interrupt();
				break;
			}
		}
		if (running.isEmpty()) {
			log.warn("Загрузки остановлены, продолжение — с последнего коммита");
		}
		else {
			log.warn("За {} с не остановились запуски {}: их подхватит повторный запуск после порога {} с",
					props.shutdownWait().toSeconds(), running, props.staleAfter().toSeconds());
		}
	}

	@Override
	public boolean isRunning() {
		return active;
	}

	@Override
	public int getPhase() {
		return Integer.MAX_VALUE;
	}

}
