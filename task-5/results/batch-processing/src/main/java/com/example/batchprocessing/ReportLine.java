package com.example.batchprocessing;

/**
 * Строка отчёта склада: номер строки в файле, исходный текст и разобранный товар.
 * Номер и текст нужны, чтобы отклонённую строку можно было найти и исправить в файле.
 */
public record ReportLine(int lineNumber, String rawLine, Product product) {

}
