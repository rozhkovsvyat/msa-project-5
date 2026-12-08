package com.example.batchprocessing;

import java.util.Optional;

/** Признак программы лояльности по артикулу из справочника loyality_data. */
@FunctionalInterface
public interface LoyalityLookup {

	Optional<String> findBySku(long productSku);

}
