package com.example.batchprocessing;

import java.time.Duration;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.ChunkListener;
import org.springframework.batch.core.scope.context.ChunkContext;
import org.springframework.dao.TransientDataAccessException;

/**
 * Пауза перед повтором чанка после временной ошибки БД.
 * Spring Retry делает паузу до отката транзакции, и строки, уже записанные в этом чанке, остаются заблокированными.
 * afterChunkError Spring Batch вызывает после отката (TaskletStep.ChunkTransactionCallback.afterCompletion),
 * поэтому пауза здесь блокировок не держит. Экземпляр создаётся на каждый запуск шага (@StepScope).
 */
public class RetryPauseListener implements ChunkListener {

	private static final Logger log = LoggerFactory.getLogger(RetryPauseListener.class);

	private static final long MAX_PAUSE_MS = 10_000;

	private final long initialPauseMs;

	private int failedInRow;

	public RetryPauseListener(Duration initialPause) {
		this.initialPauseMs = initialPause.toMillis();
	}

	@Override
	public void afterChunk(ChunkContext context) {
		failedInRow = 0;
	}

	@Override
	public void afterChunkError(ChunkContext context) {
		Object error = context.getAttribute(ChunkListener.ROLLBACK_EXCEPTION_KEY);
		if (!(error instanceof TransientDataAccessException)) {
			return;
		}
		long pause = Math.min(initialPauseMs << Math.min(failedInRow, 10), MAX_PAUSE_MS);
		failedInRow++;
		log.info("Чанк откатан, блокировки сняты. Пауза {} мс перед повтором", pause);
		try {
			Thread.sleep(pause);
		}
		catch (InterruptedException e) {
			Thread.currentThread().interrupt();
		}
	}

}
