package com.example.batchprocessing;

import static com.example.batchprocessing.ImportOutcome.*;
import static org.assertj.core.api.Assertions.assertThat;

import java.util.List;
import java.util.Map;

import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.EnumSource;

/**
 * Статусы каждого итога — как в таблице «Статусы ответа» ADR-008: ответ push-запросу Pub/Sub, ответ POST /imports
 * и код выхода клиента (0 при ответе 2xx, иначе 1 — так решает import-client.sh). Новый итог без строки в таблице
 * тест не пропустит.
 */
class ImportOutcomeTest {

	/** Итог → [Pub/Sub, /imports, код выхода клиента]. */
	private static final Map<ImportOutcome, List<Integer>> ADR_TABLE = Map.ofEntries(
			Map.entry(COMPLETED, List.of(200, 200, 0)),
			Map.entry(ALREADY_LOADED, List.of(200, 200, 0)),
			Map.entry(DATA_ERROR, List.of(200, 422, 1)),
			Map.entry(FILE_NOT_FOUND, List.of(200, 404, 1)),
			Map.entry(BAD_NAME, List.of(400, 400, 1)),
			Map.entry(FUTURE_DATE, List.of(400, 422, 1)),
			Map.entry(IN_PROGRESS, List.of(409, 409, 1)),
			Map.entry(INFRA_ERROR, List.of(503, 503, 1)),
			Map.entry(LAUNCH_CONFLICT, List.of(503, 503, 1)),
			Map.entry(SHUTTING_DOWN, List.of(503, 503, 1)),
			Map.entry(STOPPED, List.of(503, 503, 1)));

	@ParameterizedTest(name = "{0}")
	@EnumSource(ImportOutcome.class)
	void statusesAreAsInAdrTable(ImportOutcome outcome) {
		List<Integer> row = ADR_TABLE.get(outcome);
		assertThat(row).as("нет строки в таблице ADR-008 для %s", outcome).isNotNull();
		assertThat(outcome.httpStatus()).as("Pub/Sub").isEqualTo(row.get(0));
		assertThat(outcome.apiStatus()).as("/imports").isEqualTo(row.get(1));
		assertThat(outcome.apiStatus() / 100 == 2 ? 0 : 1).as("код выхода клиента").isEqualTo(row.get(2));
	}

}
