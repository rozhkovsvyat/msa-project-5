package com.example.batchprocessing;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.ItemProcessListener;
import org.springframework.batch.core.ItemReadListener;
import org.springframework.batch.item.file.FlatFileParseException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Записывает отклонённую строку в products_rejected сразу, как только ошибка найдена, в отдельной транзакции.
 * Поэтому строка остаётся в таблице, даже если чанк потом откатится, например при остановке по лимиту ошибок.
 * Ключ строки — файл, версия файла и номер строки: после перезапуска повторное чтение того же места
 * обновляет уже записанную строку, второй записи не появляется.
 */
public class RejectedLineRecorder implements ItemReadListener<ReportLine>, ItemProcessListener<ReportLine, Product> {

	private static final Logger log = LoggerFactory.getLogger(RejectedLineRecorder.class);

	private static final String SQL = """
			INSERT INTO products_rejected (inputFile, fileVersion, lineNumber, rawLine, reason, jobExecutionId)
			VALUES (?, ?, ?, ?, ?, ?)
			ON CONFLICT (inputFile, fileVersion, lineNumber) DO UPDATE SET
			    rawLine = EXCLUDED.rawLine,
			    reason = EXCLUDED.reason,
			    jobExecutionId = EXCLUDED.jobExecutionId,
			    rejectedAt = now()""";

	private final JdbcTemplate jdbcTemplate;

	private final TransactionTemplate requiresNew;

	private final String inputFile;

	private final String fileVersion;

	private final Long jobExecutionId;

	private final ImportMetrics metrics;

	public RejectedLineRecorder(JdbcTemplate jdbcTemplate, PlatformTransactionManager transactionManager,
			String inputFile, String fileVersion, Long jobExecutionId, ImportMetrics metrics) {
		this.jdbcTemplate = jdbcTemplate;
		this.requiresNew = new TransactionTemplate(transactionManager);
		this.requiresNew.setPropagationBehavior(TransactionDefinition.PROPAGATION_REQUIRES_NEW);
		this.inputFile = inputFile;
		this.fileVersion = fileVersion;
		this.jobExecutionId = jobExecutionId;
		this.metrics = metrics;
	}

	@Override
	public void onReadError(Exception ex) {
		if (ex instanceof FlatFileParseException e) {
			record(e.getLineNumber(), e.getInput(), "ошибка формата: " + rootMessage(e));
		}
	}

	@Override
	public void onProcessError(ReportLine item, Exception e) {
		if (e instanceof InvalidProductException) {
			record(item.lineNumber(), item.rawLine(), e.getMessage());
		}
	}

	private void record(int lineNumber, String rawLine, String reason) {
		log.warn("Отклонена строка {} файла {}: {} | {}", lineNumber, inputFile, reason, rawLine);
		metrics.rejectedLine();
		requiresNew.executeWithoutResult(status -> jdbcTemplate.update(SQL, inputFile, fileVersion, lineNumber,
				rawLine, truncate(reason), jobExecutionId));
	}

	private static String rootMessage(Throwable t) {
		Throwable root = t;
		while (root.getCause() != null && root.getCause() != root) {
			root = root.getCause();
		}
		String message = root.getMessage();
		return message != null ? message.lines().findFirst().orElse(message) : root.getClass().getSimpleName();
	}

	private static String truncate(String s) {
		return s == null || s.length() <= 500 ? s : s.substring(0, 500);
	}

}
