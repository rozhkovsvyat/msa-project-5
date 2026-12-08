package com.example.batchprocessing;

import java.io.IOException;
import java.io.InputStream;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HexFormat;

import org.springframework.core.io.Resource;

/**
 * Версия файла для локального POC — SHA-256 содержимого. Тот же путь с другим содержимым — другая версия
 * и новый экземпляр задания. В GCS роль версии играет номер поколения объекта (objectGeneration).
 */
final class FileVersions {

	private FileVersions() {
	}

	static String sha256(Resource resource) throws IOException {
		MessageDigest digest;
		try {
			digest = MessageDigest.getInstance("SHA-256");
		}
		catch (NoSuchAlgorithmException e) {
			throw new IllegalStateException(e);
		}
		try (InputStream in = resource.getInputStream()) {
			byte[] buffer = new byte[64 * 1024];
			int n;
			while ((n = in.read(buffer)) > 0) {
				digest.update(buffer, 0, n);
			}
		}
		return "sha256:" + HexFormat.of().formatHex(digest.digest());
	}

}
