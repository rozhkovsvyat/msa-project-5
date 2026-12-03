package com.example.batchprocessing;

import java.util.Optional;

import org.springframework.jdbc.core.DataClassRowMapper;
import org.springframework.jdbc.core.JdbcTemplate;

/** Поиск по первичному ключу loyality_data; запрос параметризован, а не склеен строкой. */
public class JdbcLoyalityLookup implements LoyalityLookup {

	private static final String SQL = "SELECT productSku, loyalityData FROM loyality_data WHERE productSku = ?";

	private final JdbcTemplate jdbcTemplate;

	private final DataClassRowMapper<Loyality> rowMapper = new DataClassRowMapper<>(Loyality.class);

	public JdbcLoyalityLookup(JdbcTemplate jdbcTemplate) {
		this.jdbcTemplate = jdbcTemplate;
	}

	@Override
	public Optional<String> findBySku(long productSku) {
		return jdbcTemplate.query(SQL, rowMapper, productSku).stream().findFirst().map(Loyality::loyalityData);
	}

}
