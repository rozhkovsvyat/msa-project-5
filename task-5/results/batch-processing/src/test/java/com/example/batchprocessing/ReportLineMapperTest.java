package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.nio.charset.StandardCharsets;

import org.junit.jupiter.api.Test;

import org.springframework.core.io.ByteArrayResource;

class ReportLineMapperTest {

	private final ReportLineMapper mapper = new ReportLineMapper();

	@Test
	void keepsLineNumberAndRawLine() throws Exception {
		ReportLine line = mapper.mapLine("1,20001,hammer,45,Loyality_off", 3);
		assertThat(line.lineNumber()).isEqualTo(3);
		assertThat(line.rawLine()).isEqualTo("1,20001,hammer,45,Loyality_off");
		assertThat(line.product()).isEqualTo(new Product(1L, 20001L, "hammer", 45L, "Loyality_off"));
	}

	@Test
	void failsOnWrongNumberOfFields() {
		assertThatThrownBy(() -> mapper.mapLine("16,80006,cement", 6)).hasMessageContaining("expected 5 actual 3");
	}

	@Test
	void fileVersionDependsOnContent() throws Exception {
		String a = FileVersions.sha256(new ByteArrayResource("1,20001,hammer,45,Loyality_off\n".getBytes(StandardCharsets.UTF_8)));
		String same = FileVersions.sha256(new ByteArrayResource("1,20001,hammer,45,Loyality_off\n".getBytes(StandardCharsets.UTF_8)));
		String fixed = FileVersions.sha256(new ByteArrayResource("1,20001,hammer,46,Loyality_off\n".getBytes(StandardCharsets.UTF_8)));
		assertThat(a).isEqualTo(same).startsWith("sha256:").isNotEqualTo(fixed);
	}

}
