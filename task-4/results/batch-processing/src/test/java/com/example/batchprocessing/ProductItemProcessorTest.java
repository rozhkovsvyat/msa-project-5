package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.util.Map;
import java.util.Optional;

import org.junit.jupiter.api.Test;

class ProductItemProcessorTest {

	private final Map<Long, String> reference = Map.of(20001L, "Loyality_on", 30001L, "Loyality_off");

	private final ProductItemProcessor processor = new ProductItemProcessor(
			sku -> Optional.ofNullable(reference.get(sku)));

	@Test
	void takesLoyalityFromReference() {
		Product result = processor.process(new Product(1L, 20001L, "hammer", 45L, "Loyality_off"));
		assertThat(result.productData()).isEqualTo("Loyality_on");
		assertThat(result.productAmount()).isEqualTo(45L);
	}

	@Test
	void referenceCanSwitchLoyalityOff() {
		Product result = processor.process(new Product(2L, 30001L, "sink", 20L, "Loyality_on"));
		assertThat(result.productData()).isEqualTo("Loyality_off");
	}

	@Test
	void keepsFileValueWhenSkuIsNotInReference() {
		Product source = new Product(3L, 40001L, "roof_shell", 256L, "Loyality_on");
		assertThat(processor.process(source)).isEqualTo(source);
	}

	@Test
	void rejectsNegativeAmount() {
		assertThatThrownBy(() -> processor.process(new Product(4L, 50001L, "priming", -1L, "Loyality_off")))
			.isInstanceOf(InvalidProductException.class)
			.hasMessageContaining("productAmount");
	}

	@Test
	void rejectsTooLongName() {
		assertThatThrownBy(
				() -> processor.process(new Product(5L, 60001L, "clapboard_extra_long_name", 1L, "Loyality_on")))
			.isInstanceOf(InvalidProductException.class)
			.hasMessageContaining("productName");
	}

	@Test
	void rejectsUnknownLoyalityValue() {
		assertThatThrownBy(() -> processor.process(new Product(6L, 70001L, "brick", 1L, "yes")))
			.isInstanceOf(InvalidProductException.class)
			.hasMessageContaining("productData");
	}

	@Test
	void rejectsMissingSku() {
		assertThatThrownBy(() -> processor.process(new Product(7L, null, "brick", 1L, "Loyality_on")))
			.isInstanceOf(InvalidProductException.class)
			.hasMessageContaining("productSku");
	}

}
