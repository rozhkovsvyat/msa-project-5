package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;

import java.sql.SQLException;

import org.junit.jupiter.api.Test;

import org.springframework.dao.CannotAcquireLockException;
import org.springframework.dao.DataAccessException;
import org.springframework.dao.DataAccessResourceFailureException;
import org.springframework.dao.TransientDataAccessException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.support.SQLErrorCodeSQLExceptionTranslator;

/**
 * Какие ошибки PostgreSQL шаг повторяет. Повтор настроен на TransientDataAccessException.
 */
class ExceptionTranslationTest {

	private final SQLErrorCodeSQLExceptionTranslator postgres = new SQLErrorCodeSQLExceptionTranslator("PostgreSQL");

	private static SQLException pg(String sqlState) {
		return new SQLException("ошибка PostgreSQL " + sqlState, sqlState);
	}

	@Test
	void lockTimeoutIsTransientWithPostgresCodes() {
		DataAccessException e = postgres.translate("insert", "INSERT", pg("55P03"));
		assertThat(e).isInstanceOf(CannotAcquireLockException.class).isInstanceOf(TransientDataAccessException.class);
	}

	@Test
	void deadlockIsTransientWithPostgresCodes() {
		assertThat(postgres.translate("insert", "INSERT", pg("40P01"))).isInstanceOf(TransientDataAccessException.class);
	}

	@Test
	void defaultJdbcTemplateTranslatorDoesNotMarkLockTimeoutTransient() {
		// Переводчик по умолчанию не знает 55P03 и возвращает null, JdbcTemplate тогда бросает UncategorizedSQLException.
		// Поэтому у writer свой JdbcTemplate с SQLErrorCodeSQLExceptionTranslator: иначе lock_timeout не повторяется.
		DataAccessException e = new JdbcTemplate().getExceptionTranslator().translate("insert", "INSERT", pg("55P03"));
		assertThat(e).isNull();
	}

	@Test
	void connectionLossIsNotTransient() {
		// 57P01 — соединение закрыто администратором или при переключении, 08006 — обрыв соединения.
		// Внутри шага такие ошибки не повторяются: задание останавливается, повторный запуск продолжает с коммита.
		for (String state : new String[] { "57P01", "08006" }) {
			DataAccessException e = postgres.translate("insert", "INSERT", pg(state));
			assertThat(e).isInstanceOf(DataAccessResourceFailureException.class)
				.isNotInstanceOf(TransientDataAccessException.class);
		}
	}

}
