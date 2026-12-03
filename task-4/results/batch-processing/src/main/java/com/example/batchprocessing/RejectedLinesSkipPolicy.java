package com.example.batchprocessing;

import org.springframework.batch.core.step.skip.SkipLimitExceededException;
import org.springframework.batch.core.step.skip.SkipPolicy;
import org.springframework.batch.item.file.FlatFileParseException;
import org.springframework.jdbc.core.JdbcTemplate;

/**
 * Лимит ошибок считается на версию файла, по таблице products_rejected.
 * Стандартный лимит Spring Batch считает пропуски внутри одного запуска шага и после перезапуска начинает с нуля.
 * Строку, из-за которой лимит превышен, RejectedLineRecorder уже записал: слушатель ошибки вызывается раньше политики.
 */
public class RejectedLinesSkipPolicy implements SkipPolicy {

	private static final String COUNT_SQL = "SELECT count(*) FROM products_rejected WHERE inputFile = ? AND fileVersion = ?";

	private final JdbcTemplate jdbcTemplate;

	private final String inputFile;

	private final String fileVersion;

	private final int limit;

	public RejectedLinesSkipPolicy(JdbcTemplate jdbcTemplate, String inputFile, String fileVersion, int limit) {
		this.jdbcTemplate = jdbcTemplate;
		this.inputFile = inputFile;
		this.fileVersion = fileVersion;
		this.limit = limit;
	}

	@Override
	public boolean shouldSkip(Throwable t, long skipCount) {
		if (!(t instanceof FlatFileParseException || t instanceof InvalidProductException)) {
			return false;
		}
		Long rejected = jdbcTemplate.queryForObject(COUNT_SQL, Long.class, inputFile, fileVersion);
		if (rejected != null && rejected <= limit) {
			return true;
		}
		throw new SkipLimitExceededException(limit, t);
	}

}
