package com.example.batchprocessing;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.dao.TransientDataAccessException;
import org.springframework.retry.RetryCallback;
import org.springframework.retry.RetryContext;
import org.springframework.retry.RetryListener;

/** Пишет в лог каждую неудачную попытку записать чанк при временной ошибке БД. */
public class RetryLoggingListener implements RetryListener {

	private static final Logger log = LoggerFactory.getLogger(RetryLoggingListener.class);

	@Override
	public <T, E extends Throwable> void onError(RetryContext context, RetryCallback<T, E> callback,
			Throwable throwable) {
		// Через тот же механизм Spring Batch проводит и пропускаемые ошибки данных; их пишет RejectedLineRecorder.
		if (throwable instanceof TransientDataAccessException) {
			log.warn("Временная ошибка БД, попытка {}: {}", context.getRetryCount(), firstLine(throwable));
		}
	}

	private static String firstLine(Throwable t) {
		Throwable root = t;
		while (root.getCause() != null && root.getCause() != root) {
			root = root.getCause();
		}
		String message = String.valueOf(root.getMessage());
		return root.getClass().getSimpleName() + ": " + message.lines().findFirst().orElse(message);
	}

}
