package com.example.batchprocessing;

import org.springframework.batch.item.file.LineMapper;
import org.springframework.batch.item.file.mapping.DefaultLineMapper;
import org.springframework.batch.item.file.mapping.RecordFieldSetMapper;
import org.springframework.batch.item.file.transform.DelimitedLineTokenizer;

/**
 * Разбирает строку CSV в Product и сохраняет рядом номер и исходный текст строки.
 * Ошибку разбора FlatFileItemReader оборачивает в FlatFileParseException с номером и текстом строки.
 */
public class ReportLineMapper implements LineMapper<ReportLine> {

	static final String[] COLUMNS = { "productId", "productSku", "productName", "productAmount", "productData" };

	private final DefaultLineMapper<Product> delegate = new DefaultLineMapper<>();

	public ReportLineMapper() {
		DelimitedLineTokenizer tokenizer = new DelimitedLineTokenizer();
		tokenizer.setNames(COLUMNS);
		delegate.setLineTokenizer(tokenizer);
		delegate.setFieldSetMapper(new RecordFieldSetMapper<>(Product.class));
	}

	@Override
	public ReportLine mapLine(String line, int lineNumber) throws Exception {
		return new ReportLine(lineNumber, line, delegate.mapLine(line, lineNumber));
	}

}
