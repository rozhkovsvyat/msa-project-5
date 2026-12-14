package com.example.batchprocessing;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;

/** Пишет в лог режим, версию Java, предел кучи и число процессоров: по ним видно настройки контейнера. */
@Component
@Order(0)
public class StartupInfo implements ApplicationRunner {

	private static final Logger log = LoggerFactory.getLogger(StartupInfo.class);

	private final ImportProperties props;

	public StartupInfo(ImportProperties props) {
		this.props = props;
	}

	@Override
	public void run(ApplicationArguments args) {
		Runtime rt = Runtime.getRuntime();
		log.info("Режим {}, Java {}, куча до {} МиБ, процессоров {}, чанк {}, лимит ошибок на файл {}, даты отчётов по поясу {}",
				props.mode(), Runtime.version(), rt.maxMemory() / (1024 * 1024), rt.availableProcessors(), props.chunkSize(),
				props.skipLimit(), props.timeZone());
	}

}
