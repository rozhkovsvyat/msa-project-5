package com.example.batchprocessing;

import java.util.HashSet;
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
 * JobOperator.stop переводит запуск в STOPPING, шаг загрузки замечает это на границе чанка и завершается со статусом
 * STOPPED. Шаг применения замечает остановку между попытками (ApplyReportTasklet). Такой запуск перезапускается
 * с последнего коммита без ожидания порога staleAfter.
 * После начала остановки новые загрузки не начинаются: ImportService отвечает SHUTTING_DOWN (HTTP 503).
 * Фаза Integer.MAX_VALUE: бин останавливается раньше веб-сервера и пула соединений, поэтому ответы на идущие
 * запросы успевают уйти.
 */
@Component
public class RunningJobs implements JobExecutionListener, SmartLifecycle {

	private static final Logger log = LoggerFactory.getLogger(RunningJobs.class);

	/** Запуск, созданный в текущем потоке: по нему ImportService отличает конфликт создания от сбоя внутри загрузки. */
	private static final ThreadLocal<Long> STARTED_IN_THREAD = new ThreadLocal<>();

	private final Set<Long> running = ConcurrentHashMap.newKeySet();

	private final JobOperator jobOperator;

	private final ImportProperties props;

	/** Принимаются ли новые загрузки. Меняется вместе с inFlight под общей блокировкой. */
	private boolean accepting;

	/** Вызовы ImportService.importFile, которые сейчас идут. */
	private int inFlight;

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

	/** Начало обработки файла. false — приложение останавливается, загрузку начинать нельзя. */
	synchronized boolean tryEnter() {
		if (!accepting) {
			return false;
		}
		inFlight++;
		return true;
	}

	synchronized void leave() {
		inFlight--;
	}

	/** Идёт ли этот запуск в текущем процессе. Такой запуск жив, даже если давно не фиксировал чанки. */
	boolean isRunningHere(long executionId) {
		return running.contains(executionId);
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
	public synchronized void start() {
		accepting = true;
	}

	@Override
	public void stop() {
		synchronized (this) {
			accepting = false;
			if (inFlight == 0) {
				return;
			}
		}
		log.warn("Остановка приложения: загрузок в работе {}, новые не принимаю, идущие останавливаю на границе чанка "
				+ "или между попытками применения отчёта",
				running.size());
		// Запуск, который успел войти до остановки, но ещё не создан, появится в running позже: проверяем в цикле.
		Set<Long> asked = new HashSet<>();
		long deadline = System.nanoTime() + props.shutdownWait().toNanos();
		while (System.nanoTime() < deadline && !idle()) {
			for (Long id : running) {
				if (asked.add(id)) {
					try {
						jobOperator.stop(id);
					}
					catch (Exception e) {
						log.warn("Не удалось остановить запуск {}: {}", id, e.toString());
					}
				}
			}
			try {
				Thread.sleep(100);
			}
			catch (InterruptedException e) {
				Thread.currentThread().interrupt();
				break;
			}
		}
		if (idle()) {
			log.warn("Загрузки остановлены, продолжение — с последнего коммита");
		}
		else {
			log.warn("За {} с не остановились запуски {}: их подхватит повторный запуск после порога {} с",
					props.shutdownWait().toSeconds(), running, props.staleAfter().toSeconds());
		}
	}

	private synchronized boolean idle() {
		return inFlight == 0;
	}

	@Override
	public synchronized boolean isRunning() {
		return accepting;
	}

	@Override
	public int getPhase() {
		return Integer.MAX_VALUE;
	}

}
