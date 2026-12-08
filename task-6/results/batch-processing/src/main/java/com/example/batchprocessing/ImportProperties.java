package com.example.batchprocessing;

import java.time.Duration;
import java.time.ZoneId;

import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.DefaultValue;

/**
 * Настройки загрузки (application.properties, префикс product-import).
 *
 * @param mode             service (по умолчанию) — принимать POST /imports и push-запросы Pub/Sub; cli (профиль cli) —
 *                         загрузить один файл при старте и завершиться
 * @param inputFile        файл отчёта в режиме cli, если он не передан аргументом --inputFile; путь — <склад>/<ГГГГ-ММ-ДД>_<смена>.csv
 * @param bucketLocation   где лежат файлы, о которых сообщает push-запрос (в POC — каталог /data)
 * @param chunkSize        строк в одной транзакции
 * @param skipLimit        сколько ошибочных строк одной версии файла можно отклонить; на следующей загрузка останавливается,
 *                         и остатки не меняются
 * @param retryLimit       сколько раз всего пробовать чанк или применение отчёта при временной ошибке БД
 * @param retryPause       пауза перед первым повтором чанка или применения, дальше вдвое больше
 * @param staleAfter       сколько запуск может не фиксировать чанки, прежде чем его считают прерванным
 * @param shutdownWait     сколько ждать остановки загрузок на границе чанка при остановке приложения
 * @param launchAttempts   сколько раз пробовать создать запуск при конфликте с параллельным запуском
 * @param timeZone         часовой пояс, в котором считается сегодняшняя дата: отчёт с датой позже неё не загружается
 * @param stagingRetention сколько загрузка может обходиться без запусков и фиксаций, прежде чем плановая очистка удалит
 *                         её строки из промежуточной таблицы
 */
@ConfigurationProperties("product-import")
public record ImportProperties(
		@DefaultValue("service") String mode,
		@DefaultValue("file:/data/wh-01/2026-11-30_1.csv") String inputFile,
		@DefaultValue("file:/data/") String bucketLocation,
		@DefaultValue("500") int chunkSize,
		@DefaultValue("10") int skipLimit,
		@DefaultValue("3") int retryLimit,
		@DefaultValue("1s") Duration retryPause,
		@DefaultValue("60s") Duration staleAfter,
		@DefaultValue("8s") Duration shutdownWait,
		@DefaultValue("10") int launchAttempts,
		@DefaultValue("Europe/Moscow") ZoneId timeZone,
		@DefaultValue("7d") Duration stagingRetention) {

	public boolean cliMode() {
		return "cli".equals(mode);
	}

}
