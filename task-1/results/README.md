# Задание 1. Выбор и реализация решения для пакетной обработки данных

**Решение — Apache Airflow 3.** Варианты и обоснование выбора — в [ADR-001](ADR-001-batch-processing-tool.md): Airflow, Spring Batch, Spring Batch + SCDF, Kubernetes CronJob, Spark, AWS Glue + Step Functions, Dagster/Prefect.

**Граница готового и своего:** готовое — расписание по событию, ветвление, повторы, письма и подключения провайдеров; своё — SQL отчёта и проверки файла статусов.

| Что | Где |
|---|---|
| Обоснование выбора | [ADR-001](ADR-001-batch-processing-tool.md) и ответы ниже |
| Код пайплайна | [poc/dags/marketing_customer_report.py](poc/dags/marketing_customer_report.py) |
| Локальное развёртывание | [poc/docker-compose.yml](poc/docker-compose.yml) |
| Данные-источники | [poc/marketing-db/](poc/marketing-db/) (PostgreSQL), [poc/scripts/generate_deliveries.py](poc/scripts/generate_deliveries.py) (CSV) |
| Сценарии, их проверка и демонстрация | [poc/run-scenarios.sh](poc/run-scenarios.sh), вывод прогона — [run-scenarios.log](run-scenarios.log), кадры — [screenshots/](screenshots/) |
| Схема стенда POC | [c4-container-poc.png](c4-container-poc.png), исходник — [c4-container-poc.puml](c4-container-poc.puml) |

## Ответы на вопросы задания

### Интеграция с BigQuery, Redshift, Kafka и Spark

Для всех четырёх систем у Airflow есть готовые пакеты-провайдеры: подключение, операторы и сенсоры уже написаны, свой код нужен только для бизнес-логики.

| Система | Провайдер | Что даёт |
|---|---|---|
| BigQuery | `apache-airflow-providers-google` (уже в официальном образе) | `BigQueryInsertJobOperator` — запросы и загрузки, `BigQueryCheckOperator` и `BigQueryValueCheckOperator` — проверки качества данных |
| Redshift | `apache-airflow-providers-amazon` (уже в образе) | `RedshiftDataOperator` — SQL через Redshift Data API, `S3ToRedshiftOperator` — загрузка из S3 через `COPY` |
| Kafka | `apache-airflow-providers-apache-kafka` (в образе нет, доустанавливается) | `ConsumeFromTopicOperator` и `ProduceToTopicOperator`, `AwaitMessageSensor` — ждать нужное сообщение; запуск DAG по сообщению — `AssetWatcher` + `MessageQueueTrigger` |
| Spark | `apache-airflow-providers-apache-spark` (в образе нет, доустанавливается) | `SparkSubmitOperator`, `SparkSqlOperator`, `SparkJDBCOperator`, декоратор `@task.pyspark` |
| Внешние API | `apache-airflow-providers-http` (уже в образе) | `HttpOperator`, `HttpSensor` |

Состав провайдеров образа `apache/airflow:3.4.0` проверен командой `airflow providers list`. Ссылки на документацию каждого — в [ADR-001](ADR-001-batch-processing-tool.md), раздел «Источники».

### Ветвления, условия и запуск по событию

- **Ветвление:** задача с `@task.branch` возвращает `task_id` следующего шага, остальные ветки получают статус «пропущен»; `@task.short_circuit` останавливает ветку совсем, если условие не выполнено.
- **Условия схождения веток:** правила запуска (trigger rules), например `none_failed_min_one_success` или `one_failed`.
- **Запуск по событию:**
  - по событию Asset («данные обновлены») — от другого DAG или через REST API;
  - с Airflow 3 — напрямую по сообщению из Kafka или SQS: `AssetWatcher` + `MessageQueueTrigger` (механизм требует triggerer, а он в этом стенде убран, поэтому в POC не показан);
  - через сенсоры (файл, HTTP, сообщение Kafka).

**В POC:** DAG стартует по событию Asset `delivery_statuses` «файл статусов доставок за день выложен», дата отчёта приходит в extra события. Затем ветвится по доле недоставленных заказов: выше 5 % — заводятся инциденты, иначе обычный отчёт.

### Fallback, retry и письма из коробки

Да. Повторы и письма — параметры, обходные ветки — правила запуска; в коде остаётся только решение «эту ошибку не повторять».

- **Retry:** `retries`, `retry_delay`, `retry_exponential_backoff`, `max_retry_delay` на задачу или на весь DAG. С Airflow 3.3 есть ещё `retry_policy`: правила «на какую ошибку повторять, на какую падать сразу»; в POC хватило `AirflowFailException`.
- **Fallback:**
  - `AirflowFailException` — упасть сразу, без повторов;
  - правила `one_failed` и `all_done` — обходная ветка, если основной шаг упал;
  - `on_failure_callback` — действие после исчерпания повторов.
- **Письма:** провайдер smtp — `SmtpNotifier` в колбэках DAG или задачи, а также `EmailOperator`.

**В POC:** 3 повтора на каждый шаг. Перед n-й повторной попыткой Airflow ждёт от 20·2ⁿ⁻¹ до 40·2ⁿ⁻¹ секунд, но не больше 5 минут. Ошибки данных (неизвестный статус, повтор `order_id`, пустые `order_id` или `status`, битый формат) бросают `AirflowFailException` и не повторяются. Письма об успехе и сбое уходят из колбэков DAG через `SmtpNotifier` в Mailpit — локальный почтовый ящик. Обходная ветка (fallback) в POC не показана: реакцией на сбой служит письмо, а не обходной шаг.

### Развёртывание в облаке

Целевой вариант — **Cloud Composer**, управляемый Airflow в Google Cloud. Основной источник отчёта по заданию — BigQuery, он живёт в Google Cloud, и Composer держит Airflow рядом с ним; Redshift во втором облаке подключается подключением `aws_default` с ключом из Secret Manager, поэтому решение не привязывается к одному облаку. Версию Airflow, метабазу и воркеров задаёт и поддерживает сервис — своей инфраструктуры нет.

Что остаётся и что меняется при переносе:

- DAG тот же, что в POC: расписание по событию, ветвление, повторы и письма описаны кодом DAG, а не стендом.
- Образ сервиса в Composer свой, не образ POC: провайдеры Kafka и Spark, которых нет в базовом образе, доустанавливаются через requirements.txt. Версию Airflow задаёт управляемый сервис, DAG использует возможности 3.2+.
- DAG-и доставляются из Git или бакета, метабаза — управляемая БД, подключения и пароли переезжают из переменных окружения в Secret Manager.

Amazon MWAA — зеркальный вариант, если основная площадка AWS; официальный Helm-чарт — если нужен контроль версии Airflow и свой Kubernetes. Отличаются они только способом доставки DAG-ов и установкой провайдеров; сравнение вариантов — в [ADR-001](ADR-001-batch-processing-tool.md).

## POC

Отчёт маркетинга по клиентам за день: статусы доставок из CSV + заказы, платежи и клиенты из PostgreSQL → витрина по клиентам и CSV-выгрузка.

### Схема POC

![C2 POC: путь данных от службы доставки до письма](c4-container-poc.png)

Путь данных: служба доставки кладёт CSV в `data/incoming` и шлёт событие Asset; планировщик Airflow читает файл потоком в промежуточную таблицу базы-источника, считает витрину и инциденты SQL-ом, пишет CSV-выгрузку в `data/reports` и шлёт письмо. Исходник схемы — [c4-container-poc.puml](c4-container-poc.puml).

### Стенд

`docker compose` из официального compose Airflow 3.4.0; Celery, Redis и triggerer убраны — отложенных задач и наблюдателей в POC нет, хватает LocalExecutor:

- `airflow-apiserver` (UI и REST, порт 8080), `airflow-scheduler`, `airflow-dag-processor`, `airflow-db` (метабаза);
- `marketing-db` — PostgreSQL-источник: 100 000 клиентов, 1 000 000 заказов за ноябрь 2026, платежи по 97 % заказов;
- `mailpit` — почтовый ящик для писем (UI на порту 8025);
- `delivery-files` — выкладывает в `data/outbox` три файла статусов по 1 млн строк (~44 МБ):
  - 2026-12-01 — обычный день, 3 % недоставленных;
  - 2026-12-02 — проблемный день, 9 %;
  - 2026-12-03 — битый файл.

Даты файлов — легенда данных: это дни, за которые маркетинг ждёт отчёт, а не даты прогонов стенда.

### Пайплайн `marketing_customer_report`

1. `resolve_source` — дата отчёта из события или параметра и путь к файлу. Нет файла или даты — падение без повторов; два события с разными датами в одном запуске — тоже падение, чтобы не потерять отчёт за одну из дат.
2. `load_delivery_statuses` — чтение источника «файловая система».
   - Файл идёт в PostgreSQL потоком, проверки выполняются по его копии, результат — в промежуточной таблице `stg_delivery_status`.
   - Проверки: заголовок, пустые `order_id` или `status`, неизвестные статусы, повторы `order_id`.
   - День в промежуточной таблице заменяется одной транзакцией: повторный запуск идемпотентен и для неё, и для инцидентов.
3. `build_customer_report` — чтение источника «база данных» и расчёт витрины `customer_delivery_report`: статусы + заказы + платежи + клиенты по каждому клиенту, считает PostgreSQL. Возвращает метрики: клиентов, заказов, недоставленных и их долю, а также сколько статусов из файла не нашлось в заказах.
4. `check_delivery_failures` — анализ данных и ветвление. Доля недоставленных выше порога (параметр, по умолчанию 5 %) → `register_delivery_incidents`, иначе → `no_incidents`.
5. `register_delivery_incidents` — клиенты с двумя и более недоставленными заказами попадают в `delivery_incidents`: список маркетингу для компенсаций. Ветка `no_incidents`, наоборот, удаляет инциденты за дату, если прошлый запуск их завёл.
6. `export_report` — витрина за дату в CSV `data/reports/customer_report_<дата>.csv`. Запускается после любой из веток (`none_failed_min_one_success`).

Письмо об успехе содержит дату, цифры отчёта, расхождение двух источников, выбранную ветку и путь к выгрузке. Письмо о сбое — упавший шаг, номер попытки и ссылку на запуск в UI.

Строки данных через Airflow не идут: XCom несёт только пути и метрики, поэтому память воркеров не зависит от объёма файла.

### Как запустить

Нужны Docker, bash, curl и jq.

```bash
cd task-1/results/poc
mkdir -p logs data/incoming data/outbox data/reports   # каталоги стенда, до подъёма
docker compose up -d --wait                            # ~2 мин: миграция метабазы, заливка 1 млн заказов
docker compose run --rm delivery-files                 # три файла статусов в data/outbox (~20 с)
./run-scenarios.sh                                     # 4 сценария с проверками, ~2,5 мин
```

- Airflow — http://localhost:8080, логин и пароль `airflow` / `airflow`.
- Письма — http://localhost:8025.
- Остановить и удалить данные: `docker compose down -v`.

Стенд собран и проверен на Docker Desktop (Windows). На Linux перед `up` задайте пользователя, от которого писать в общие каталоги: `AIRFLOW_UID=$(id -u) docker compose up -d --wait`. Без этого каталоги `./logs` и `./data` создадутся за uid 50000, и хост не сможет писать в каталоги, созданные контейнером (и наоборот).

### Сценарии

Скрипт сам выкладывает файл за службу доставки и отправляет событие через REST API Airflow, затем проверяет статусы шагов и письма. Прогон 10.12.2026 на стенде, поднятом по инструкции выше, — все проверки `OK`, полный вывод в [run-scenarios.log](run-scenarios.log).

| № | Сценарий | Что произошло |
|---|---|---|
| 1 | Обычный день 2026-12-01 | Успех за ~28 с. Загружено 1 000 000 строк, недоставлено 3,01 % → ветка `no_incidents`, `register_delivery_incidents` пропущен. Выгрузка 99 992 клиентов (3,2 МБ). Письмо «отчёт за 2026-12-01 готов». |
| 2 | Проблемный день 2026-12-02 | Недоставлено 9,05 % → ветка `register_delivery_incidents`: 22 968 клиентов в инцидентах, `no_incidents` пропущен. Письмо с отметкой «доля недоставленных выше порога». |
| 3 | База-источник остановлена до шага загрузки | Попытка 1 `load_delivery_statuses` упала: `failed to resolve host 'marketing-db'`. Через 40 с (скриншоты 04–05), после запуска базы, попытка 2 прошла, затем весь пайплайн. Письмо об успехе. |
| 4 | Битый файл 2026-12-03 | `load_delivery_statuses` упал с первой попытки, без повторов — в выводе прогона у шага `попыток 1`: `неизвестные статусы доставки [('lost???', 10)]`. Остальные шаги — `upstream_failed`. Письмо «СБОЙ на шаге load_delivery_statuses». |

### Скриншоты

| Файл | Что видно |
|---|---|
| [01-dag-overview.png](screenshots/01-dag-overview.png) | DAG с расписанием по Asset `delivery_statuses`, сетка четырёх запусков: три успешных, один упавший |
| [02-graph-regular-day.png](screenshots/02-graph-regular-day.png) | Граф запуска 1: выбрана ветка `no_incidents`, инциденты пропущены |
| [03-graph-incidents-branch.png](screenshots/03-graph-incidents-branch.png) | Граф запуска 2: выбрана ветка `register_delivery_incidents` |
| [04-retry-attempt-1-db-down.png](screenshots/04-retry-attempt-1-db-down.png) | Попытка 1 загрузки упала, база недоступна |
| [05-retry-attempt-2-success.png](screenshots/05-retry-attempt-2-success.png) | Попытка 2: загружено 1 000 000 строк |
| [06-bad-file-fails-without-retry.png](screenshots/06-bad-file-fails-without-retry.png) | Битый файл: `AirflowFailException`, одна попытка |
| [07-asset-events.png](screenshots/07-asset-events.png) | События Asset с датой отчёта и запущенные ими DAG-и |
| [08-mailpit-inbox.png](screenshots/08-mailpit-inbox.png) | Четыре письма: три об успехе, одно о сбое |
| [09-mail-success.png](screenshots/09-mail-success.png) | Письмо об успехе: цифры отчёта, без инцидентов |
| [10-mail-success-incidents.png](screenshots/10-mail-success-incidents.png) | Письмо об успехе с инцидентами |
| [11-mail-failure.png](screenshots/11-mail-failure.png) | Письмо о сбое с упавшим шагом и ссылкой на запуск |

### Ограничения POC

- Kafka, BigQuery, Redshift и Spark в POC не поднимались: задание требует чтение из БД или файловой системы. Как они подключаются — в ответах выше и в ADR. Запуск DAG напрямую из Kafka (`AssetWatcher` + `MessageQueueTrigger`) в этом стенде не показан: он требует triggerer, а triggerer убран вместе с Celery и Redis.
- Секреты (пароли PostgreSQL, вход в UI, JWT-секрет API) лежат в `docker-compose.yml` — только для локального запуска. В облаке их хранит хранилище секретов.
- LocalExecutor и одна метабаза без реплик — конфигурация POC, не для промышленной эксплуатации.
- Метрики (StatsD/OpenTelemetry) в POC не включались; мониторинг — UI Airflow, скриншоты 01–06.
- Сценарий 3 останавливает базу-источник до шага загрузки, поэтому обрыв соединения посреди `COPY` и откат транзакции не проверялись. Целостность держится тем, что день перезаливается одной транзакцией — это видно в коде DAG.
