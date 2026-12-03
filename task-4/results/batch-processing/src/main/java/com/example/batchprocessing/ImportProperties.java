package com.example.batchprocessing;

import java.time.Duration;

import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.DefaultValue;

/**
 * Настройки загрузки (application.properties, префикс product-import).
 *
 * @param mode           cli — загрузить один файл и завершиться, service — принимать push-запросы Pub/Sub
 * @param inputFile      файл отчёта в режиме cli, если он не передан аргументом --inputFile
 * @param bucketLocation где лежат файлы, о которых сообщает push-запрос (в POC — каталог /data)
 * @param chunkSize      строк в одной транзакции
 * @param skipLimit      сколько ошибочных строк одной версии файла можно отклонить, прежде чем остановить загрузку
 * @param retryLimit     сколько раз пробовать чанк при временной ошибке БД
 * @param retryPause     пауза перед первым повтором чанка, дальше вдвое больше
 * @param staleAfter     сколько запуск может не фиксировать чанки, прежде чем его считают прерванным
 * @param shutdownWait   сколько ждать остановки загрузок на границе чанка при остановке приложения
 * @param launchAttempts сколько раз пробовать создать запуск при конфликте с параллельным запуском
 */
@ConfigurationProperties("product-import")
public record ImportProperties(
		@DefaultValue("cli") String mode,
		@DefaultValue("classpath:product-data.csv") String inputFile,
		@DefaultValue("file:/data/") String bucketLocation,
		@DefaultValue("500") int chunkSize,
		@DefaultValue("10") int skipLimit,
		@DefaultValue("3") int retryLimit,
		@DefaultValue("1s") Duration retryPause,
		@DefaultValue("60s") Duration staleAfter,
		@DefaultValue("8s") Duration shutdownWait,
		@DefaultValue("5") int launchAttempts) {

	public boolean cliMode() {
		return "cli".equals(mode);
	}

}
