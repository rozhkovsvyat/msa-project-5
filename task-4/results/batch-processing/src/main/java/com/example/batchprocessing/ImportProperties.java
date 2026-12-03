package com.example.batchprocessing;

import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.DefaultValue;

/**
 * Настройки загрузки (application.properties, префикс product-import).
 *
 * @param inputFile  файл отчёта, если он не передан аргументом --inputFile
 * @param chunkSize  строк в одной транзакции
 * @param skipLimit  сколько ошибочных строк можно пропустить, прежде чем остановить загрузку
 * @param retryLimit сколько раз пробовать записать чанк при временной ошибке БД
 */
@ConfigurationProperties("product-import")
public record ImportProperties(
		@DefaultValue("classpath:product-data.csv") String inputFile,
		@DefaultValue("500") int chunkSize,
		@DefaultValue("10") int skipLimit,
		@DefaultValue("3") int retryLimit) {
}
