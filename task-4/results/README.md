# Задание 4. ETL на Spring Batch: отчёт склада → данные лояльности → `products`

**Решение — сервис пакетной загрузки на Spring Boot 3 и Spring Batch 5.** Обоснование, C4 и альтернативы — в [ADR-004](ADR-004-spring-batch-etl.md): Spring Batch-сервис, Jakarta Batch в WildFly, Spring Batch + SCDF, Airflow и Cloud Composer, Spark и Dataproc, Dataflow, скрипт в CronJob или Cloud Run jobs, Cloud Batch.

| Что | Где |
|---|---|
| Анализ проблем, требования, решение, альтернативы, риски | [ADR-004](ADR-004-spring-batch-etl.md) |
| C4: контекст, контейнеры To Be, компоненты задания | [c4-context.png](c4-context.png), [c4-container-to-be.png](c4-container-to-be.png), [c4-component-batch.png](c4-component-batch.png) и исходники `.puml` рядом |
| Java-проект | [batch-processing/](batch-processing/), задание — [BatchConfiguration.java](batch-processing/src/main/java/com/example/batchprocessing/BatchConfiguration.java) |
| docker compose с PostgreSQL | [batch-processing/docker-compose.yml](batch-processing/docker-compose.yml) |
| CSV-файлы | [product-data.csv](batch-processing/src/main/resources/product-data.csv) и [loyality_data.csv](batch-processing/src/main/resources/loyality_data.csv) из шаблона, отчёты для сценариев — [batch-processing/data/](batch-processing/data/), большие файлы генерирует [generate-data.sh](batch-processing/scripts/generate-data.sh) |
| Сценарии и их проверка | [run-scenarios.sh](batch-processing/run-scenarios.sh), вывод прогона — [run-scenarios.log](batch-processing/run-scenarios.log) |
| Замер размера чанка | [chunk-benchmark.sh](batch-processing/scripts/chunk-benchmark.sh), [chunk-benchmark.log](batch-processing/chunk-benchmark.log) |
| Демонстрация | [screenshots/](screenshots/) |

## Ответы на «Что нужно сделать»

### Проанализируйте проблемы в кейсе

Под низкой нагрузкой система работает, под высокой — отчёты «висят», обновления теряются. Причина — в способе обработки, а не в бизнес-логике:

- остатки обновляются построчно, каждая строка — отдельная операция;
- файл обрабатывается синхронно в монолите, пользователь ждёт конца загрузки;
- обработка масштабируется только вместе с монолитом на одной VM;
- длинные операции на общей БД блокируют API партнёров;
- ошибку в одной строке исправляют перезагрузкой всего файла, а причину сбоя ищут по логам VM.

Полная таблица П1–П8 с тем, что закрывает решение, — в [ADR, «Проблемы в кейсе»](ADR-004-spring-batch-etl.md#проблемы-в-кейсе).

### Архитектурное решение на Spring Batch: ADR и C4

- ERP только проверяет формат файла, кладёт его в GCS и сразу отвечает «принят».
- GCS публикует событие о новом файле в Pub/Sub.
- Сервис пакетной загрузки в GKE забирает событие и запускает задание Spring Batch.
- Файл идёт чанками по 500 строк: проверка строки → признак лояльности из `loyality_data` → upsert в `products`.
- Позиция загрузки хранится в `JobRepository` в PostgreSQL: после сбоя загрузка продолжается с последнего коммита.
- Ошибочные строки пропускаются (до 10 на файл) и сохраняются с причиной, временные ошибки БД повторяются.
- Итог уходит в Pub/Sub, ERP показывает его пользователю.

Расчёт чанка по формуле урока 5 и замеры, развёртывание в GCP под 100–150 параллельных загрузок — в [ADR, «Решение»](ADR-004-spring-batch-etl.md#решение).

### Альтернативы помимо Spring Batch

Рассмотрены семь вариантов, у каждого — доводы за и против и условие, при котором его стоит выбрать: [ADR, «Альтернативы»](ADR-004-spring-batch-etl.md#альтернативы). Там же сводная таблица по требованиям.

### POC: `product-data.csv` → `loyality_data` → `products`

Задание `importProductJob` из одного шага:

1. Читает CSV.
2. Проверяет строку: id и артикул больше нуля, название есть и не длиннее 20 символов, остаток не отрицательный, признак — `Loyality_on` или `Loyality_off`.
3. Берёт признак лояльности из таблицы `loyality_data` по `productSku`. Нет артикула в справочнике — остаётся значение из файла.
4. Пишет чанк в `products`: новая позиция добавляется, существующая обновляется.

Справочник `loyality_data` заполняется из `loyality_data.csv` шаблона при создании базы.

### Запустите docker compose, создайте таблицы по `schema-all.sql`, покажите логи и `products`

- Таблицы создаёт сам PostgreSQL при первом старте пустой базы: `schema-all.sql` подключён в `docker-entrypoint-initdb.d`. Ручных шагов нет.
- `docker compose up` поднимает базу и приложение, приложение загружает `product-data.csv`.
- Логи и таблица до и после — сценарий 1 ниже и скриншоты 02–04.

## POC

### Стенд

`docker compose`, проект `msa5-task4`:

- `postgresdb` — PostgreSQL 16. Порт на хосте — 5433 из `.env`, потому что 5432 на этой машине занят. В базе `productsdb`:
  - `products` — результат;
  - `loyality_data` — справочник лояльности;
  - `products_rejected` — отклонённые строки;
  - `BATCH_*` — `JobRepository`.
- `app` — образ `batch-processing`: Java-приложение, лимит памяти 512 МиБ. Одна загрузка — один запуск контейнера. Файл — параметр `--inputFile`, по умолчанию `classpath:product-data.csv`. Код выхода: 0 — успех или файл уже загружен, 1 — сбой загрузки.

Настройки задания — `product-import.*` в [application.properties](batch-processing/src/main/resources/application.properties):

| Параметр | Значение |
|---|---|
| Чанк | 500 строк |
| Лимит пропусков | 10 строк на файл |
| Повторы | 3 попытки, пауза 1 с, затем 2 с |
| Ожидание чужой блокировки строки | 2 с (`lock_timeout`) |

### Как запустить

Нужны Docker, bash и JDK 17 или новее. Собиралось на JDK 21 (Temurin), байт-код — под Java 17. На Windows скрипты запускаются в Git Bash.

```bash
cd task-4/results/batch-processing
./gradlew build                     # jar и 7 тестов проверки строк
docker compose build                # образ batch-processing
APP_LOG_LEVEL=DEBUG docker compose up -d app && docker compose wait app && docker compose logs app
docker compose run --rm app --inputFile=file:/data/report-2026-12-04.csv   # любой файл из data/
./run-scenarios.sh                  # 7 сценариев с проверками на чистой базе, ~3 мин
./scripts/chunk-benchmark.sh 100 500 2000 5000   # замер чанков на 400 000 строк, ~6 мин
docker compose down -v              # остановить и удалить данные
```

- `APP_LOG_LEVEL=DEBUG` — в логе каждая строка до и после обогащения. По умолчанию — INFO: только итоги.
- Если путь к профилю пользователя Windows содержит кириллицу, тестовый процесс Gradle не стартует. Помогает `GRADLE_USER_HOME` с латинским путём, например `GRADLE_USER_HOME=D:/gradle-home ./gradlew build`.

### Сценарии

Прогон 03.12.2026 на чистой базе — все проверки `OK`, полный вывод в [run-scenarios.log](batch-processing/run-scenarios.log). Полные логи приложения скрипт пишет в `logs/`, в репозиторий они не входят.

| № | Сценарий | Что произошло |
|---|---|---|
| 1 | `docker compose up` с `product-data.csv` из шаблона | COMPLETED за 106 мс: 5 строк в `products`. У SKU 20001, 30001 и 50001 `Loyality_off` из файла заменён на `Loyality_on` из `loyality_data`. SKU 40001 в справочнике нет — остался признак из файла |
| 2 | Тот же файл ещё раз | WARN «файл уже загружен успешно», код выхода 0. Новых запусков в `JobRepository` нет, в `products` по-прежнему 5 строк |
| 3 | Отчёт за следующий день: те же товары с новыми остатками и новый товар | Upsert: остаток hammer 45 → 30, добавлен brick, 6 строк. Ошибки ключа нет |
| 4 | Отчёт с 4 верными и 5 ошибочными строками | COMPLETED: записано 4, пропущено 5. 2 строки не разобрались при чтении (`12a` вместо числа, 3 поля вместо 5), 3 не прошли проверку (остаток −5, длинное название, признак `yes`). Все 5 — в логе и в `products_rejected` с причиной, у ошибок формата — номера строк 5 и 6 |
| 5 | Сбой и продолжение: 10 000 строк, в строках 7001–7012 остаток не число — 12 ошибок при лимите 10 | Запуск 4: FAILED, `SkipLimitExceededException`, код выхода 1. До сбоя зафиксированы 14 чанков — 7 000 строк. Файл исправлен, запуск 5 того же экземпляра задания прочитал только оставшиеся 3 000 строк, COMPLETED. В `products` все 10 000 |
| 6 | Другая транзакция держит строку hammer | Попытка 1 через 2 с упала по `lock_timeout`, в логе WARN «Временная ошибка БД, попытка 1». Блокировку сняли, повтор чанка прошёл: 1 откат, COMPLETED за 3,5 с, остаток hammer = 28 |
| 7 | Производительность | 2 000 строк: задание 0,73 с, контейнер со стартом JVM 4,4 с — цель 30 с. 20 загрузок по 2 000 строк одновременно: все COMPLETED, от 0,86 до 2,53 с, в среднем 2,1 с. 400 000 строк одним файлом: 78,6 с, 801 коммит, пик памяти 150 МиБ при лимите 512 МиБ |

100–150 параллельных загрузок и масштабирование в GKE прогоном не проверены: в POC один ПК и одна база, 20 загрузок одновременно.

### Размер чанка

Тот же файл на 400 000 строк с разным чанком, прогон 03.12.2026 ([chunk-benchmark.log](batch-processing/chunk-benchmark.log)):

| Чанк | Коммитов | Время, с | Строк/с | Пик памяти, МиБ |
|:-:|:-:|:-:|:-:|:-:|
| 100 | 4 001 | 99,3 | 4 027 | 150 |
| 500 | 801 | 81,4 | 4 916 | 156 |
| 2 000 | 201 | 75,8 | 5 278 | 162 |
| 5 000 | 81 | 75,8 | 5 278 | 165 |

Почему выбрано 500, а не 2 000 или 5 000, — в [ADR](ADR-004-spring-batch-etl.md#размер-чанка).

### Скриншоты

| Файл | Что видно |
|---|---|
| [01-build.png](screenshots/01-build.png) | `./gradlew clean build`: один исполняемый jar, 7 тестов, сборка образа |
| [02-before.png](screenshots/02-before.png) | Файл отчёта, справочник лояльности, таблицы в PostgreSQL, `products` пуста |
| [03-job-log.png](screenshots/03-job-log.png) | Лог задания: каждая строка до и после обогащения, итог загрузки |
| [04-products-after.png](screenshots/04-products-after.png) | `products` после загрузки |
| [05-rerun-and-upsert.png](screenshots/05-rerun-and-upsert.png) | Сценарии 2 и 3: повтор того же файла и отчёт за следующий день |
| [06-skip-rejected.png](screenshots/06-skip-rejected.png) | Сценарий 4: пропуски в логе и `products_rejected` |
| [07-restart.png](screenshots/07-restart.png) | Сценарий 5: сбой на 7 000 строках и продолжение |
| [08-retry.png](screenshots/08-retry.png) | Сценарий 6: ожидание блокировки и повтор чанка |
| [09-performance.png](screenshots/09-performance.png) | Сценарий 7: 2 000 строк, 20 загрузок параллельно, 400 000 строк |

### Что исправлено в шаблоне

Шаблон — `task-4/initial`, в нём ничего не менялось. Доработанный проект — `batch-processing/`.

| Где | Что было | Что сделано |
|---|---|---|
| `schema-all.sql` | У `products` два `PRIMARY KEY` — скрипт не выполняется | Ключ — `productId`, `productSku NOT NULL`. Добавлена `products_rejected` |
| `Dockerfile` | Образа `openjdk:24-slim` нет в Docker Hub, сборка падает | `eclipse-temurin:21-jre` |
| `build.gradle` | Драйвер PostgreSQL 42.2.5 2018 года | Версия драйвера — из Spring Boot 3.5.3 (42.7.7) |
| `build.gradle` + `Dockerfile` | Gradle кладёт в `build/libs` два jar — исполняемый и `-plain`, а `COPY build/libs/*.jar app.jar` берёт по маске | `-plain` jar отключён, в `build/libs` один исполняемый jar |
| `docker-compose.yml` | `depends_on` ждал только старта контейнера PostgreSQL, а не готовности базы | Проверка готовности `pg_isready` и `condition: service_healthy` |
| `docker-compose.yml` | Таблицы предлагалось создавать вручную уже после запуска, а приложение стартует сразу | `schema-all.sql` выполняется при первом старте базы |
| `docker-compose.yml` | Таблица `loyality_data` нигде не заполнялась | `loyality_data.csv` загружается при создании базы |
| `docker-compose.yml` | Устаревший атрибут `version` (Compose предупреждает), образ `postgres` без версии | Атрибута нет, `postgres:16-alpine` |
| `README.md` шаблона | Образ собирается как `batch-processin`, а compose ждёт `batch-processing` | Образ собирает `docker compose build` |
| `application.properties` | `spring.jpa.hibernate.ddl-auto` при проекте без JPA | Удалено |
| Java | Читатель, процессор, запись, шаг и задание — `todo` | Реализованы, плюс проверка строк, skip, retry, перезапуск |

Отличия от эталона `task-4/complete`:

- там запись — простой `INSERT`. Повторная загрузка того же `productId` нарушит первичный ключ — вывод по коду, прогоном не проверялось. Здесь — upsert, сценарии 2 и 3;
- запрос к справочнику собирается конкатенацией строки, каждая строка пишется в лог на INFO. Здесь — параметризованный запрос и DEBUG.

Найдено прогонами POC и исправлено:

- **Параллельные загрузки.** По умолчанию Spring Batch создаёт запуск в `SERIALIZABLE`: 2 из 20 одновременных загрузок разных файлов падали с ошибкой сериализации (40001). Теперь — `spring.batch.jdbc.isolation-level-for-create=read_committed`, все 20 проходят. Цена — в рисках ADR (Р6).
- **Повтор при блокировке.** Ошибка `lock_timeout` внутри batch-вставки приходила как `UncategorizedSQLException` и не повторялась. Для записи задан явный `SQLErrorCodeSQLExceptionTranslator`, теперь это `CannotAcquireLockException`, и чанк повторяется (сценарий 6).

### Ограничения POC

- Одна база `productsdb` вместо двух — БД номенклатуры и БД справочных данных.
- Файл с локального диска (`file:/data/…`) вместо GCS. Pub/Sub нет. Загрузка стартует при запуске контейнера, одна загрузка на контейнер. Запуск по событию и несколько заданий в одном поде — только в ADR, прогоном не проверены.
- У отклонённых строк, не прошедших проверку, номер строки не сохраняется — только текст строки и причина.
- В файле нет даты отчёта: старый отчёт, загруженный после нового, перезапишет остаток (ADR, Р3).
- Признак лояльности ищется отдельным запросом на каждую строку — главное узкое место на больших файлах.
- Пароли в `.env` и `application.properties` — только для локального запуска.
