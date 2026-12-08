# Задание 1. Выбор и реализация решения для пакетной обработки данных

**Решение — Apache Airflow 3.** Варианты и обоснование выбора — в [ADR-001](ADR-001-batch-processing-tool.md): Airflow, Spring Batch, Spring Batch + SCDF, Kubernetes CronJob, Spark, AWS Glue + Step Functions, Dagster/Prefect.

| Что | Где |
|---|---|
| Обоснование выбора | [ADR-001](ADR-001-batch-processing-tool.md) и ответы ниже |
| Код пайплайна | [poc/dags/marketing_customer_report.py](poc/dags/marketing_customer_report.py) |
| Локальное развёртывание | [poc/docker-compose.yml](poc/docker-compose.yml) |
| Данные-источники | [poc/marketing-db/](poc/marketing-db/) (PostgreSQL), [poc/scripts/generate_deliveries.py](poc/scripts/generate_deliveries.py) (CSV) |
| Сценарии и их проверка | [poc/run-scenarios.sh](poc/run-scenarios.sh), вывод прогона — [run-scenarios.log](run-scenarios.log) |
| Демонстрация | [screenshots/](screenshots/) |

## Ответы на вопросы задания

### Интеграция с BigQuery, Redshift, Kafka и Spark

Для всех четырёх систем у Airflow есть готовые пакеты-провайдеры: подключение, операторы и сенсоры уже написаны, свой код нужен только для бизнес-логики.

| Система | Провайдер | Что даёт |
|---|---|---|
| BigQuery | `apache-airflow-providers-google` (уже в официальном образе) | `BigQueryInsertJobOperator` — запросы и загрузки, `BigQueryCheckOperator` и `BigQueryValueCheckOperator` — проверки качества данных |
| Redshift | `apache-airflow-providers-amazon` (уже в образе) | `RedshiftDataOperator` — SQL через Redshift Data API, `S3ToRedshiftOperator` — загрузка из S3 через `COPY` |
| Kafka | `apache-airflow-providers-apache-kafka` (доставляется в образ) | `ConsumeFromTopicOperator` и `ProduceToTopicOperator`, `AwaitMessageSensor` — ждать нужное сообщение; запуск DAG по сообщению — `AssetWatcher` + `MessageQueueTrigger` |
| Spark | `apache-airflow-providers-apache-spark` (доставляется в образ) | `SparkSubmitOperator`, `SparkSqlOperator`, `SparkJDBCOperator`, декоратор `@task.pyspark` |
| Внешние API | `apache-airflow-providers-http` (уже в образе) | `HttpOperator`, `HttpSensor` |

Состав провайдеров образа `apache/airflow:3.4.0` проверен командой `airflow providers list`. Ссылки на документацию каждого — в разделе «Источники» [ADR](ADR-001-batch-processing-tool.md#источники).

### Ветвления, условия и запуск по событию

Всё это есть.

- **Ветвление:** задача с `@task.branch` возвращает `task_id` следующего шага, остальные ветки получают статус «пропущен».
- **Условия схождения веток:** правила запуска (trigger rules), например `none_failed_min_one_success` или `one_failed`.
- **Запуск по событию:**
  - по событию Asset («данные обновлены») — от другого DAG или через REST API;
  - с Airflow 3 — напрямую по сообщению из Kafka или SQS: `AssetWatcher` + `MessageQueueTrigger`;
  - через сенсоры (файл, HTTP, сообщение Kafka).

**В POC:** DAG стартует по событию Asset `delivery_statuses` «файл статусов доставок за день выложен», дата отчёта приходит в extra события. Затем ветвится по доле недоставленных заказов: выше 5 % — заводятся инциденты, иначе обычный отчёт.

### Fallback, retry и письма из коробки

Да, всё это настраивается параметрами, без своего кода.

- **Retry:** `retries`, `retry_delay`, `retry_exponential_backoff`, `max_retry_delay` на задачу или на весь DAG. С Airflow 3.3 есть ещё `retry_policy`: правила «на какую ошибку повторять, на какую падать сразу».
- **Fallback:**
  - `AirflowFailException` — упасть сразу, без повторов;
  - правила `one_failed` и `all_done` — обходная ветка, если основной шаг упал;
  - `on_failure_callback` — действие после исчерпания повторов.
- **Письма:** провайдер smtp — `SmtpNotifier` в колбэках DAG или задачи, а также `EmailOperator`.

**В POC:** 3 повтора на каждый шаг. Перед n-й повторной попыткой Airflow ждёт от 20·2ⁿ⁻¹ до 40·2ⁿ⁻¹ секунд, но не больше 5 минут. Ошибки данных (неизвестный статус, повтор `order_id`, битый формат) бросают `AirflowFailException` и не повторяются. Письма об успехе и сбое уходят из колбэков DAG через `SmtpNotifier` в Mailpit — локальный почтовый ящик.

### Развёртывание в облаке

- **Google Cloud** — Cloud Composer, управляемый Airflow; BigQuery подключается провайдером google.
- **AWS** — Amazon MWAA; Redshift подключается провайдером amazon.
- **Свой или любой Kubernetes** — официальный Helm-чарт Airflow с KubernetesExecutor (под на задачу) или CeleryExecutor.

Во всех вариантах DAG-и те же, что в POC. Меняются только способ доставки DAG-ов (Git или бакет), база метаданных (управляемая БД) и секреты: подключения переезжают из переменных окружения в Secret Manager, Secrets Manager или Vault.

## POC

Отчёт маркетинга по клиентам за день: статусы доставок из CSV + заказы, платежи и клиенты из PostgreSQL → витрина по клиентам и CSV-выгрузка.

### Стенд

`docker compose` из официального compose Airflow 3.4.0, Celery и Redis убраны — для POC хватает LocalExecutor:

- `airflow-apiserver` (UI и REST, порт 8080), `airflow-scheduler`, `airflow-dag-processor`, `airflow-db` (метаданные);
- `marketing-db` — PostgreSQL-источник: 100 000 клиентов, 1 000 000 заказов за ноябрь 2026, платежи по 97 % заказов;
- `mailpit` — почтовый ящик для писем (UI на порту 8025);
- `delivery-files` — выкладывает в `data/outbox` три файла статусов по 1 млн строк (~44 МБ):
  - 2026-12-01 — обычный день, 3 % недоставленных;
  - 2026-12-02 — проблемный день, 9 %;
  - 2026-12-03 — битый файл.

### Пайплайн `marketing_customer_report`

1. `resolve_source` — дата отчёта из события или параметра и путь к файлу. Нет файла или даты — падение без повторов.
2. `load_delivery_statuses` — чтение источника «файловая система».
   - Файл идёт в PostgreSQL потоком (`COPY` кусками по 1 МБ) во временную таблицу.
   - Проверки: заголовок, неизвестные статусы, повторы `order_id`.
   - Затем staging за дату заменяется одной транзакцией: повторный запуск идемпотентен.
3. `build_customer_report` — чтение источника «база данных» и расчёт витрины `customer_delivery_report`: статусы + заказы + платежи + клиенты по каждому клиенту, считает PostgreSQL. Возвращает метрики: клиентов, заказов, недоставленных и их долю.
4. `check_delivery_failures` — анализ данных и ветвление. Доля недоставленных выше порога (параметр, по умолчанию 5 %) → `register_delivery_incidents`, иначе → `no_incidents`.
5. `register_delivery_incidents` — клиенты с двумя и более недоставленными заказами попадают в `delivery_incidents`: список маркетингу для компенсаций.
6. `export_report` — витрина за дату в CSV `data/reports/customer_report_<дата>.csv`. Запускается после любой из веток (`none_failed_min_one_success`).

Письмо об успехе содержит дату, цифры отчёта, выбранную ветку и путь к выгрузке. Письмо о сбое — упавший шаг, номер попытки и ссылку на запуск в UI.

Строки данных через Airflow не идут: XCom несёт только пути и метрики, поэтому память воркеров не зависит от объёма файла.

### Как запустить

Нужны Docker, bash, curl и jq.

```bash
cd task-1/results/poc
docker compose up -d --wait              # ~1,5 мин: образы, миграция метабазы, заливка 1 млн заказов
docker compose run --rm delivery-files   # три файла статусов в data/outbox (~20 с)
./run-scenarios.sh                       # 4 сценария с проверками, ~2,5 мин
```

- Airflow — http://localhost:8080, логин и пароль `airflow` / `airflow`.
- Письма — http://localhost:8025.
- Остановить и удалить данные: `docker compose down -v`.

### Сценарии

Скрипт сам выкладывает файл за службу доставки и отправляет событие через REST API Airflow, затем проверяет статусы шагов и письма. Прогон 02.12.2026 на чистом стенде — все проверки `OK`, полный вывод в [run-scenarios.log](run-scenarios.log).

| № | Сценарий | Что произошло |
|---|---|---|
| 1 | Обычный день 2026-12-01 | Успех за ~18 с. Загружено 1 000 000 строк, недоставлено 3,01 % → ветка `no_incidents`, `register_delivery_incidents` пропущен. Выгрузка 99 992 клиентов (3,2 МБ). Письмо «отчёт за 2026-12-01 готов». |
| 2 | Проблемный день 2026-12-02 | Недоставлено 9,05 % → ветка `register_delivery_incidents`: 22 968 клиентов в инцидентах, `no_incidents` пропущен. Письмо с отметкой «доля недоставленных выше порога». |
| 3 | База-источник остановлена во время загрузки | Попытка 1 `load_delivery_statuses` упала: `failed to resolve host 'marketing-db'`. Через 39 с, после запуска базы, попытка 2 прошла, затем весь пайплайн. Письмо об успехе. |
| 4 | Битый файл 2026-12-03 | `load_delivery_statuses` упал с первой попытки, без повторов: `неизвестные статусы доставки [('lost???', 10)]`. Остальные шаги — `upstream_failed`. Письмо «СБОЙ на шаге load_delivery_statuses». |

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

- Kafka, BigQuery, Redshift и Spark в POC не поднимались: задание требует чтение из БД или файловой системы. Как они подключаются — в ответах выше и в ADR.
- Секреты (пароли PostgreSQL, вход в UI) лежат в `docker-compose.yml` — только для локального запуска. В облаке их хранит секрет-хранилище.
- LocalExecutor и одна база метаданных без реплик — конфигурация POC, не прода.
