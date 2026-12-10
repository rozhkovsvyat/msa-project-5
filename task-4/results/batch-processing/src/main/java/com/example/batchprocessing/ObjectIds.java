package com.example.batchprocessing;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.InvalidPathException;
import java.nio.file.Path;
import java.util.regex.Pattern;

/**
 * Проверка objectId — пути файла внутри бакета (в POC — внутри каталога product-import.bucket-location).
 * <p>
 * Разрешён только белый список: сегменты из латинских букв, цифр, точки, подчёркивания и дефиса, первый символ
 * сегмента — буква или цифра, длина не больше 512. Так отсекаются {@code ..} и {@code .}, ведущий {@code /},
 * {@code \} и любые %-последовательности. Проверять только буквальное {@code ..} мало: Spring декодирует
 * {@code %2e%2e} в {@code ..} уже при открытии файла. Для бакета в файловой системе дополнительно сверяется
 * канонический путь: он должен остаться внутри каталога бакета (защита и от символических ссылок).
 * Обход через {@code %2e%2e} покрыт тестом {@code ObjectIdsTest}.
 */
final class ObjectIds {

	static final int MAX_LENGTH = 512;

	private static final Pattern ALLOWED = Pattern
		.compile("^[A-Za-z0-9][A-Za-z0-9._-]*(/[A-Za-z0-9][A-Za-z0-9._-]*)*$");

	private static final String FILE_PREFIX = "file:";

	private ObjectIds() {
	}

	/** Формат: не пустой, не длиннее {@link #MAX_LENGTH}, только сегменты из белого списка. */
	static boolean isValid(String objectId) {
		return objectId != null && !objectId.isEmpty() && objectId.length() <= MAX_LENGTH
				&& ALLOWED.matcher(objectId).matches();
	}

	/** Формат и канонический путь внутри бакета. */
	static boolean isValid(String objectId, String bucketLocation) {
		return isValid(objectId) && staysInBucket(objectId, bucketLocation);
	}

	/**
	 * Канонический путь файла внутри каталога бакета. Для бакета не в файловой системе (например, gs://) каталогов
	 * для обхода нет, и хватает проверки формата.
	 */
	static boolean staysInBucket(String objectId, String bucketLocation) {
		if (bucketLocation == null || !bucketLocation.startsWith(FILE_PREFIX)) {
			return true;
		}
		try {
			Path bucket = realPath(new File(bucketLocation.substring(FILE_PREFIX.length())).toPath());
			Path target = realPath(bucket.resolve(objectId));
			return !target.equals(bucket) && target.startsWith(bucket);
		}
		catch (IOException | InvalidPathException | SecurityException e) {
			return false;
		}
	}

	/**
	 * Реальный путь: символические ссылки раскрыты у самой глубокой существующей части пути, остаток добавлен как есть.
	 * Файла может ещё не быть (тогда итог — FILE_NOT_FOUND, а не отказ). {@code File.getCanonicalPath} на Windows
	 * ссылки не раскрывает, {@code toRealPath} раскрывает везде.
	 */
	private static Path realPath(Path path) throws IOException {
		Path absolute = path.toAbsolutePath().normalize();
		Path existing = absolute;
		while (existing != null && !Files.exists(existing)) {
			existing = existing.getParent();
		}
		if (existing == null) {
			return absolute;
		}
		return existing.toRealPath().resolve(existing.relativize(absolute)).normalize();
	}

}
