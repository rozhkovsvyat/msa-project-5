package com.example.batchprocessing;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.dao.DataAccessException;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.transaction.TransactionException;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * Режим service: плановая очистка промежуточной таблицы по HTTP-запросу. В облаке запрос раз в сутки шлёт Cloud Scheduler
 * с OIDC-токеном своего сервисного аккаунта, как push-подписка. Планировщик внутри приложения здесь не подходит:
 * Cloud Run выделяет процессор экземпляру только на время запроса, а при минимуме экземпляров 0 приложения ночью
 * может не быть вовсе.
 */
@RestController
@ConditionalOnProperty(name = "product-import.mode", havingValue = "service", matchIfMissing = true)
public class MaintenanceController {

	private static final Logger log = LoggerFactory.getLogger(MaintenanceController.class);

	private final StagingCleanup stagingCleanup;

	public MaintenanceController(StagingCleanup stagingCleanup) {
		this.stagingCleanup = stagingCleanup;
	}

	/** 200 и итог очистки. 503, если БД недоступна: Cloud Scheduler повторит запрос по своей политике повторов. */
	@PostMapping("/maintenance/staging-cleanup")
	public ResponseEntity<String> stagingCleanup() {
		try {
			return ResponseEntity.ok(stagingCleanup.run().text());
		}
		catch (DataAccessException | TransactionException e) {
			log.error("Очистка промежуточной таблицы не выполнена: {}", ImportService.firstLine(e));
			return ResponseEntity.status(HttpStatus.SERVICE_UNAVAILABLE)
				.body("очистка не выполнена: " + ImportService.firstLine(e));
		}
	}

}
