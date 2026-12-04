package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.LocalDate;

import org.junit.jupiter.api.Test;

/**
 * Склад, дата и смена из пути объекта: {@code <склад>/<ГГГГ-ММ-ДД>_<смена>.csv}.
 */
class ReportNameTest {

	private static final String BUCKET = "file:/data/";

	@Test
	void warehouseDateAndShiftFromPath() {
		assertThat(ReportName.parse("file:/data/wh-01/2026-12-04_2.csv", BUCKET))
			.contains(new ReportName("wh-01", LocalDate.of(2026, 12, 4), 2));
	}

	@Test
	void warehouseIsTheLastDirectory() {
		assertThat(ReportName.parse("file:/data/generated/wh-kill/2026-12-04_1.csv", BUCKET))
			.contains(new ReportName("wh-kill", LocalDate.of(2026, 12, 4), 1));
		assertThat(ReportName.parse("wh-7/2026-01-31_9.csv", BUCKET))
			.contains(new ReportName("wh-7", LocalDate.of(2026, 1, 31), 9));
	}

	@Test
	void fileInBucketRootHasNoWarehouse() {
		assertThat(ReportName.parse("file:/data/2026-12-04_1.csv", BUCKET)).isEmpty();
		assertThat(ReportName.parse("2026-12-04_1.csv", BUCKET)).isEmpty();
		// Вне бакета склад — тоже каталог файла.
		assertThat(ReportName.parse("file:/reports/wh-05/2026-12-04_1.csv", BUCKET))
			.contains(new ReportName("wh-05", LocalDate.of(2026, 12, 4), 1));
	}

	@Test
	void nameNotByConventionIsRejected() {
		assertThat(ReportName.parse("file:/data/wh-01/report-2026-12-04.csv", BUCKET)).isEmpty();
		assertThat(ReportName.parse("file:/data/wh-01/2026-12-04.csv", BUCKET)).isEmpty();
		assertThat(ReportName.parse("file:/data/wh-01/2026-12-04_0.csv", BUCKET)).isEmpty();
		assertThat(ReportName.parse("file:/data/wh-01/2026-12-04_10.csv", BUCKET)).isEmpty();
		assertThat(ReportName.parse("file:/data/WH-01/2026-12-04_1.csv", BUCKET)).isEmpty();
		assertThat(ReportName.parse("file:/data/wh-01/2026-12-04_1.CSV", BUCKET)).isEmpty();
		assertThat(ReportName.parse(null, BUCKET)).isEmpty();
	}

	@Test
	void impossibleDateIsRejected() {
		assertThat(ReportName.parse("file:/data/wh-01/2026-02-30_1.csv", BUCKET)).isEmpty();
		assertThat(ReportName.parse("file:/data/wh-01/2026-13-01_1.csv", BUCKET)).isEmpty();
	}

}
