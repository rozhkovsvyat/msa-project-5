package com.example.batchprocessing;

import java.util.Set;
import java.util.concurrent.atomic.AtomicLong;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.batch.core.ExitStatus;
import org.springframework.batch.core.StepExecution;
import org.springframework.batch.core.StepExecutionListener;
import org.springframework.batch.item.ItemProcessor;

/**
 * Transform: проверяет строку отчёта и берёт признак лояльности из справочника loyality_data.
 * Если артикула в справочнике нет, остаётся значение из файла.
 * Экземпляр создаётся на каждый запуск шага (@StepScope), поэтому счётчики не смешиваются между загрузками.
 */
public class ProductItemProcessor implements ItemProcessor<ReportLine, Product>, StepExecutionListener {

	private static final Logger log = LoggerFactory.getLogger(ProductItemProcessor.class);

	static final int MAX_NAME_LENGTH = 20; // productName VARCHAR(20)

	static final Set<String> LOYALITY_VALUES = Set.of("Loyality_on", "Loyality_off");

	private final LoyalityLookup loyalityLookup;

	private final AtomicLong changed = new AtomicLong();

	private final AtomicLong foundInReference = new AtomicLong();

	private final AtomicLong notInReference = new AtomicLong();

	public ProductItemProcessor(LoyalityLookup loyalityLookup) {
		this.loyalityLookup = loyalityLookup;
	}

	@Override
	public Product process(final ReportLine line) {
		Product product = line.product();
		validate(product);

		var reference = loyalityLookup.findBySku(product.productSku());
		if (reference.isEmpty()) {
			notInReference.incrementAndGet();
			log.debug("Строка {}: артикула {} нет в loyality_data, признак из файла {}", line.lineNumber(),
					product.productSku(), product.productData());
			return product;
		}
		foundInReference.incrementAndGet();
		String loyality = reference.get();
		if (!loyality.equals(product.productData())) {
			changed.incrementAndGet();
		}
		Product transformed = new Product(product.productId(), product.productSku(), product.productName(),
				product.productAmount(), loyality);
		log.debug("Строка {}: {} → {}", line.lineNumber(), product, transformed);
		return transformed;
	}

	static void validate(Product p) {
		if (p.productId() == null || p.productId() <= 0) {
			throw new InvalidProductException("productId должен быть положительным: " + p.productId());
		}
		if (p.productSku() == null || p.productSku() <= 0) {
			throw new InvalidProductException("productSku должен быть положительным: " + p.productSku());
		}
		if (p.productName() == null || p.productName().isBlank()) {
			throw new InvalidProductException("пустое productName");
		}
		if (p.productName().length() > MAX_NAME_LENGTH) {
			throw new InvalidProductException(
					"productName длиннее " + MAX_NAME_LENGTH + " символов: " + p.productName());
		}
		if (p.productAmount() == null || p.productAmount() < 0) {
			throw new InvalidProductException("productAmount не может быть отрицательным: " + p.productAmount());
		}
		if (!LOYALITY_VALUES.contains(p.productData())) {
			throw new InvalidProductException("productData должен быть Loyality_on или Loyality_off: " + p.productData());
		}
	}

	@Override
	public void beforeStep(StepExecution stepExecution) {
		changed.set(0);
		foundInReference.set(0);
		notInReference.set(0);
	}

	@Override
	public ExitStatus afterStep(StepExecution stepExecution) {
		log.info("Лояльность по loyality_data: найдено в справочнике {}, признак изменён у {}, нет в справочнике {}",
				foundInReference.get(), changed.get(), notInReference.get());
		return stepExecution.getExitStatus();
	}

}
