package com.example.batchprocessing;

import java.time.Clock;
import java.time.DateTimeException;
import java.time.LocalDate;
import java.util.Optional;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Склад, дата и номер смены отчёта — из пути объекта: {@code <склад>/<ГГГГ-ММ-ДД>_<смена>.csv}.
 * Путь задаёт ERP, когда сохраняет файл в GCS: она знает склад сотрудника и смену. Содержимое файла не меняется,
 * поэтому формат выгрузки на складах прежний. Склад — каталог, в котором лежит файл; путь считается от корня
 * бакета (в POC — каталог /data), поэтому файл в корне бакета склада не имеет.
 *
 * @param warehouse  код склада: строчные латинские буквы, цифры и дефис, до 40 символов
 * @param reportDate дата отчёта
 * @param shift      номер смены за день, от 1 до 9
 */
public record ReportName(String warehouse, LocalDate reportDate, int shift) {

	static final String CONVENTION = "<склад>/<ГГГГ-ММ-ДД>_<смена>.csv";

	private static final Pattern PATH = Pattern
		.compile("(?:^|.*/)([a-z0-9][a-z0-9-]{0,39})/(\\d{4}-\\d{2}-\\d{2})_([1-9])\\.csv$");

	static Optional<ReportName> parse(String inputFile, String bucketLocation) {
		if (inputFile == null) {
			return Optional.empty();
		}
		String objectPath = bucketLocation != null && !bucketLocation.isEmpty() && inputFile.startsWith(bucketLocation)
				? inputFile.substring(bucketLocation.length()) : inputFile;
		Matcher m = PATH.matcher(objectPath);
		if (!m.matches()) {
			return Optional.empty();
		}
		try {
			return Optional.of(new ReportName(m.group(1), LocalDate.parse(m.group(2)), Integer.parseInt(m.group(3))));
		}
		catch (DateTimeException e) {
			return Optional.empty();
		}
	}

	/**
	 * Дата отчёта позже сегодняшней в часовом поясе компании (решение владельца 04.12.2026). Отчёт за день, который
	 * ещё не наступил, — ошибка даты в ERP: из-за правила «старый отчёт не затирает новый» он заблокировал бы обновление
	 * строк склада настоящими отчётами до этой даты.
	 */
	boolean fromFuture(Clock clock) {
		return reportDate.isAfter(LocalDate.now(clock));
	}

	@Override
	public String toString() {
		return "склад " + warehouse + ", " + reportDate + ", смена " + shift;
	}

}
