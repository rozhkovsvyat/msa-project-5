package com.example.batchprocessing;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.SkipListener;
import org.springframework.batch.item.file.FlatFileParseException;
import org.springframework.jdbc.core.JdbcTemplate;

/**
 * Пропущенные строки пишет в лог и в таблицу products_rejected. По ней сотрудник склада видит, что исправить.
 * Spring Batch вызывает слушатель перед фиксацией чанка, в той же транзакции.
 */
public class ProductSkipListener implements SkipListener<Product, Product> {

	private static final Logger log = LoggerFactory.getLogger(ProductSkipListener.class);

	private static final String SQL = """
			INSERT INTO products_rejected (inputFile, lineNumber, rawLine, reason)
			VALUES (?, ?, ?, ?)""";

	private final JdbcTemplate jdbcTemplate;

	private final String inputFile;

	public ProductSkipListener(JdbcTemplate jdbcTemplate, String inputFile) {
		this.jdbcTemplate = jdbcTemplate;
		this.inputFile = inputFile;
	}

	@Override
	public void onSkipInRead(Throwable t) {
		if (t instanceof FlatFileParseException e) {
			String reason = "ошибка формата: " + rootMessage(e);
			log.warn("Пропущена строка {} файла {}: {} | {}", e.getLineNumber(), inputFile, reason, e.getInput());
			jdbcTemplate.update(SQL, inputFile, e.getLineNumber(), e.getInput(), truncate(reason));
		}
		else {
			log.warn("Пропущена строка файла {}: {}", inputFile, t.toString());
			jdbcTemplate.update(SQL, inputFile, null, null, truncate(t.toString()));
		}
	}

	@Override
	public void onSkipInProcess(Product item, Throwable t) {
		log.warn("Пропущен товар productId={} файла {}: {}", item.productId(), inputFile, t.getMessage());
		jdbcTemplate.update(SQL, inputFile, null, item.toString(), truncate(t.getMessage()));
	}

	@Override
	public void onSkipInWrite(Product item, Throwable t) {
		log.warn("Не записан товар productId={} файла {}: {}", item.productId(), inputFile, t.getMessage());
		jdbcTemplate.update(SQL, inputFile, null, item.toString(), truncate(t.getMessage()));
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
