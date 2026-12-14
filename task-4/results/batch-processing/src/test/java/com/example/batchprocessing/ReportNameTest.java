package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Clock;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;
import java.time.ZoneOffset;

import org.junit.jupiter.api.Test;

/**
 * Склад, дата и смена из пути объекта: {@code <склад>/<ГГГГ-ММ-ДД>_<смена>.csv}. Отчёт с датой позже сегодняшней.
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
	void reportFromFutureByCompanyTimeZone() {
		ZoneId moscow = ZoneId.of("Europe/Moscow");
		ReportName today = new ReportName("wh-01", LocalDate.of(2026, 12, 4), 2);
		ReportName tomorrow = new ReportName("wh-01", LocalDate.of(2026, 12, 5), 1);
		ReportName yesterday = new ReportName("wh-01", LocalDate.of(2026, 12, 3), 1);
		// 23:59:59 по Москве 04.12: завтрашний отчёт ещё из будущего, сегодняшний и вчерашний — нет.
		Clock beforeMidnight = Clock.fixed(Instant.parse("2026-12-04T20:59:59Z"), moscow);
		assertThat(tomorrow.fromFuture(beforeMidnight)).isTrue();
		assertThat(today.fromFuture(beforeMidnight)).isFalse();
		assertThat(yesterday.fromFuture(beforeMidnight)).isFalse();
		// Через секунду в Москве уже 05.12, хотя по UTC ещё 04.12: дату считает пояс компании, а не UTC.
		Clock afterMidnight = Clock.fixed(Instant.parse("2026-12-04T21:00:00Z"), moscow);
		assertThat(tomorrow.fromFuture(afterMidnight)).isFalse();
		assertThat(tomorrow.fromFuture(Clock.fixed(Instant.parse("2026-12-04T21:00:00Z"), ZoneOffset.UTC))).isTrue();
	}

	@Test
	void impossibleDateIsRejected() {
		assertThat(ReportName.parse("file:/data/wh-01/2026-02-30_1.csv", BUCKET)).isEmpty();
		assertThat(ReportName.parse("file:/data/wh-01/2026-13-01_1.csv", BUCKET)).isEmpty();
	}

}
