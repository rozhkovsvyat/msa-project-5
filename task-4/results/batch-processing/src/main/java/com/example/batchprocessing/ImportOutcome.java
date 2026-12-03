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
