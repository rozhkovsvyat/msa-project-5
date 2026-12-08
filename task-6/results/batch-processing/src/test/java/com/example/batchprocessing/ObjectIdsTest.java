package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.NullAndEmptySource;
import org.junit.jupiter.params.provider.ValueSource;

/** objectId: белый список сегментов и канонический путь внутри бакета (ревью 08.12.2026, обход через %2e%2e). */
class ObjectIdsTest {

	@ParameterizedTest
	@NullAndEmptySource
	@ValueSource(strings = { "%2e%2e/%2e%2e/tmp/wh-01/2026-11-30_1.csv", "wh-01/../x", "/abs", "a\\b", " ", "./wh-01/x.csv",
			"wh-01//x.csv", "wh-01/", "wh-01/%2e%2e/x.csv", "wh 01/2026-11-30_1.csv" })
	void rejectsPathsOutsideWhitelist(String objectId) {
		assertThat(ObjectIds.isValid(objectId)).isFalse();
		assertThat(ObjectIds.isValid(objectId, "file:/data/")).isFalse();
	}

	@ParameterizedTest
	@ValueSource(strings = { "wh-01/2026-11-30_1.csv", "generated/wh-big/2026-12-06_1.csv" })
	void acceptsBucketPaths(String objectId) {
		assertThat(ObjectIds.isValid(objectId)).isTrue();
		assertThat(ObjectIds.isValid(objectId, "file:/data/")).isTrue();
	}

	@Test
	void rejectsTooLongObjectId() {
		String objectId = "a".repeat(ObjectIds.MAX_LENGTH + 1);
		assertThat(ObjectIds.isValid(objectId)).isFalse();
		assertThat(ObjectIds.isValid("a".repeat(ObjectIds.MAX_LENGTH))).isTrue();
	}

	@Test
	void nonFileBucketReliesOnWhitelistOnly() {
		assertThat(ObjectIds.isValid("wh-01/2026-11-30_1.csv", "gs://reports/")).isTrue();
		assertThat(ObjectIds.isValid("%2e%2e/x.csv", "gs://reports/")).isFalse();
	}

	@Test
	void rejectsSymlinkLeadingOutsideBucket(@TempDir Path dir) throws IOException {
		Path bucket = Files.createDirectory(dir.resolve("bucket"));
		Path outside = Files.createDirectories(dir.resolve("outside/wh-01"));
		Files.writeString(outside.resolve("2026-11-30_1.csv"), "x");
		try {
			Files.createSymbolicLink(bucket.resolve("link"), dir.resolve("outside"));
		}
		catch (IOException | UnsupportedOperationException | SecurityException e) {
			Assumptions.abort("символические ссылки недоступны: " + e);
		}
		String location = "file:" + bucket.toAbsolutePath() + "/";

		assertThat(ObjectIds.isValid("link/wh-01/2026-11-30_1.csv")).isTrue();
		assertThat(ObjectIds.isValid("link/wh-01/2026-11-30_1.csv", location)).isFalse();
		assertThat(ObjectIds.isValid("wh-01/2026-11-30_1.csv", location)).isTrue();
	}

}
