package com.example.batchprocessing;

/**
 * Итог обработки одного файла и как о нём сообщить вызывающему.
 * Код выхода — для запуска контейнера на файл (режим cli), HTTP-статус — для push-подписки Pub/Sub (режим service):
 * 200 подтверждает сообщение, любой другой статус возвращает его в очередь на повторную доставку.
 */
public enum ImportOutcome {

	COMPLETED(0, 200, "загружен"),

	ALREADY_LOADED(0, 200, "эта версия файла уже загружена"),

	DATA_ERROR(1, 200, "ошибок в данных больше лимита, нужен исправленный файл"),

	FILE_NOT_FOUND(1, 200, "файл не найден"),

	IN_PROGRESS(2, 409, "эту версию файла загружает другой запуск, повторить позже"),

	INFRA_ERROR(3, 503, "сбой инфраструктуры, повтор продолжит с последнего коммита"),

	/** Запуск не создан за product-import.launch-attempts попыток: каждый раз мешал параллельный запуск. */
	LAUNCH_CONFLICT(3, 503, "запуск не создан из-за параллельных запусков, повторить позже"),

	/** Запрос пришёл, когда приложение уже останавливается: загрузка не начата. */
	SHUTTING_DOWN(3, 503, "сервис останавливается, загрузка не начата, повторить позже"),

	/**
	 * Загрузку остановил SIGTERM. В режиме cli процесс в это время уже завершается по сигналу, поэтому Docker
	 * показывает код 143 (128 + 15), а код 3 виден только в строке итога в логе.
	 */
	STOPPED(3, 503, "загрузка остановлена вместе с приложением, повтор продолжит с последнего коммита");

	private final int exitCode;

	private final int httpStatus;

	private final String description;

	ImportOutcome(int exitCode, int httpStatus, String description) {
		this.exitCode = exitCode;
		this.httpStatus = httpStatus;
		this.description = description;
	}

	public int exitCode() {
		return exitCode;
	}

	public int httpStatus() {
		return httpStatus;
	}

	public String description() {
		return description;
	}

}
