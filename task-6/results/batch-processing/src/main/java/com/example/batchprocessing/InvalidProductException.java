package com.example.batchprocessing;

/** Строка отчёта прочитана, но нарушает правила данных. Такую строку пропускаем и сохраняем в products_rejected. */
public class InvalidProductException extends RuntimeException {

	public InvalidProductException(String message) {
		super(message);
	}

}
