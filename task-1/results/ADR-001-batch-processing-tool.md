# ADR-001. Инструмент пакетной обработки для маркетинговой отчётности

- **Статус:** принято, 02.12.2026
- **Решение:** Apache Airflow 3 — оркестратор пайплайнов. Данные считают движки: PostgreSQL или DWH на SQL, при росте объёма — Spark.

## Контекст

Маркетинг объединяет данные клиентов из нескольких источников:

- CSV-файлы статусов доставок в файловом хранилище;
- PostgreSQL: заказы, платежи, расширенные данные о пользователях;
- Kafka: цепочка событий изменения заказа.

Текущая система обработки не справляется с нагрузкой и не даёт нужных функций. За один запуск пайплайна приходит около 1 млн записей.

Требования задания:

| № | Требование |
|---|---|
| К1 | Готовые интеграции с BigQuery, Redshift, Kafka, Spark и внешними API |
| К2 | Гибкий пайплайн: ветвления, условия, запуск по событию |
| К3 | Обходной путь при сбое (fallback), повторы, письма на почту — из коробки |
| К4 | Встроенный мониторинг и оповещения |
| К5 | Локальное развёртывание для демонстрации и перенос в облако без переписывания |
| К6 | Объём ~1 млн записей за запуск с запасом на рост |
| К7 | Источники в двух облаках: BigQuery — Google Cloud, Redshift — AWS. Решение не должно привязывать к одному из них |

## Рассмотренные варианты

### 1. Apache Airflow

Пайплайн — DAG на Python в Git.

- **К1:** готовые провайдеры есть для всех систем из задания.
  - BigQuery — `BigQueryInsertJobOperator`, `BigQueryCheckOperator`.
  - Redshift — `RedshiftDataOperator`, `S3ToRedshiftOperator`.
  - Kafka — `ProduceToTopicOperator`, `ConsumeFromTopicOperator`, `AwaitMessageSensor`.
  - Spark — `SparkSubmitOperator`, `SparkSqlOperator`, `SparkJDBCOperator`.
  - Внешние API — `HttpOperator`, `HttpSensor`.
- **К2:** ветвление через `@task.branch`, правила запуска (trigger rules). Запуск по событию — через Assets, а с Airflow 3 и напрямую из Kafka или SQS: `AssetWatcher` + `MessageQueueTrigger`.
- **К3:** повторы с экспоненциальной паузой. С 3.3 есть `retry_policy` — решение «повторять или падать» по типу ошибки. Обходные ветки — правила `one_failed` и `all_done`. Письма — `SmtpNotifier`.
- **К4:** в UI видны сетка запусков, граф, диаграмма Ганта и логи каждой попытки. Метрики отдаются через StatsD или OpenTelemetry в Prometheus и Grafana.
- **К5:** локально — официальный docker-compose. В облаке — управляемые сервисы самих облаков: Cloud Composer в Google Cloud, Amazon MWAA в AWS. Либо официальный Helm-чарт в любом Kubernetes. Один и тот же DAG работает везде.

**Минусы:**

- Airflow управляет шагами, но сам данные не обрабатывает: тяжёлые вычисления надо отдавать базе или Spark.
- Своя инфраструктура: планировщик, API-сервер, база метаданных.
- Запуск измеряется секундами, а не миллисекундами.
- Команде нужен Python.

### 2. Spring Batch

Библиотека для Java-приложения: chunk-обработка, перезапуск с места падения через `JobRepository`, retry и skip.

- **К1:** готовых модулей для BigQuery, Redshift и Spark нет. Это JDBC или SDK облака и свой код.
- **К2:** ветвление внутри одного Job — через `JobFlow` и `Decision`. Запуск по событию — свой слушатель Kafka или HTTP-эндпоинт.
- **К3:** retry и skip — да. Письма — свой `JobExecutionListener`.
- **К4:** метрики через Micrometer. Интерфейса запусков нет.
- Расписание и зависимости между разными Job — внешний инструмент: CronJob, Quartz или Airflow.

Урок 4 называет условия, при которых Spring Batch хватает: одна нода, простые зависимости, мало внешних интеграций. Здесь интеграций много, поэтому условия не выполнены.

### 3. Spring Batch + Spring Cloud Data Flow (SCDF)

Добавляет к Spring Batch UI, REST, централизованное расписание, цепочки задач и запуск из Kafka.

- **Главный довод против:** с апреля 2025 года SCDF не развивается как open source ([объявление Spring](https://spring.io/blog/2025/04/21/spring-cloud-data-flow-commercial)). Последняя открытая ветка — 2.11.x, новые версии выходят только для клиентов Tanzu. Новую систему на замороженной открытой ветке или на платной лицензии одного вендора строить не стоит.
- **К1:** готовых модулей для BigQuery, Redshift и Spark по-прежнему нет. Задачи — только Spring-приложения.

### 4. Kubernetes CronJob со скриптами

Запуск контейнера по расписанию.

- Нет зависимостей между шагами, ветвлений и запуска по событию.
- Повтор есть только для пода целиком (`backoffLimit`), писем нет.
- Пайплайн нигде не виден целиком.

Подходит для независимой регулярной выгрузки (это задание 3), но не для пайплайна из нескольких источников с ветвлением (К2, К3, К4).

### 5. Apache Spark как основной инструмент

Движок распределённых вычислений, а не оркестратор: расписания, ветвлений между задачами, повторов шагов и писем в нём нет.

Для 1 млн записей кластер избыточен: в POC весь отчёт по 1 млн строк PostgreSQL собирает за 4 с. Spark остаётся шагом пайплайна на случай роста объёмов — через `SparkSubmitOperator`.

### 6. Облачные сервисы: AWS Glue + Step Functions

Управляемые сервисы без своей инфраструктуры:

- Glue — ETL;
- Step Functions — шаги, ветвления, повторы.

Против:

- **К7:** решение живёт только в AWS, а BigQuery — в Google Cloud.
- **К5:** целиком локально не развернуть.
- Пайплайн описан на языке состояний AWS. При смене облака его придётся переписать.

### 7. Dagster или Prefect

Современные Python-оркестраторы с похожими возможностями: ветвления, повторы, события, интеграции с облаками.

Против, по сравнению с Airflow:

- нет управляемых сервисов у самих Google Cloud и AWS, есть только облака компаний-разработчиков (Dagster+, Prefect Cloud);
- меньше готовых операторов для систем из задания.

Явных преимуществ для этого кейса нет.

## Сравнение

| Вариант | К1 интеграции | К2 ветвления и события | К3 fallback, retry, email |
|---|---|---|---|
| Airflow | готовые провайдеры для всех четырёх | да | из коробки |
| Spring Batch | свой код | внутри Job | retry/skip, письма — свой код |
| Spring Batch + SCDF | свой код | да | частично |
| K8s CronJob | свой код | нет | только перезапуск пода |
| Spark | Kafka и JDBC встроены, оркестрации нет | нет | нет |
| Glue + Step Functions | AWS — да, BigQuery — свой код | да (EventBridge) | retry/catch, письма через SNS |
| Dagster / Prefect | интеграции есть, меньше готовых | да | да |

| Вариант | К4 мониторинг | К5 локально → облако | К7 без привязки к облаку | Открытая лицензия и развитие |
|---|---|---|---|---|
| Airflow | UI + StatsD/OTel | compose → Composer, MWAA, Helm | да | Apache 2.0, развивается |
| Spring Batch | Micrometer, без UI | да | да | Apache 2.0, развивается |
| Spring Batch + SCDF | UI | да | да | open source остановлен в 2025 |
| K8s CronJob | только kubectl и логи | да | да | да |
| Spark | Spark UI одного задания | да | да | да |
| Glue + Step Functions | консоль AWS | только AWS | нет | закрытый сервис |
| Dagster / Prefect | UI | да | да | open core |

## Решение

Выбираем **Apache Airflow 3**. Это единственный вариант, где все требования К1–К7 закрываются готовыми средствами, без своего кода.

Цена решения — отдельная инфраструктура и Python. В облаке инфраструктуру снимает управляемый сервис, а DAG-и на Python пишет та же команда, что и SQL-шаги.

Чтобы Airflow оставался оркестратором, а не узким местом:

- строки данных не проходят через Airflow: XCom несёт только пути и метрики, а грузят и считают PostgreSQL, DWH или Spark;
- пакет — файл за день. Файл идёт в базу потоком (`COPY` кусками по 1 МБ) одной транзакцией, поэтому повтор перезаливает его целиком. На 1 млн строк это около 3 с, держать контрольные точки внутри файла дешевле не выйдет;
- временные сбои (источник недоступен) лечатся повторами: 3 попытки с растущей паузой. Ошибки данных (битый файл) падают сразу, без повторов, и шлют письмо;
- POC работает на LocalExecutor. В облаке — CeleryExecutor или KubernetesExecutor: под на задачу, задачи друг от друга изолированы.

## Последствия

- POC — `poc/` в этой папке: локальный Airflow 3.4, пайплайн с ветвлением, повторами и письмами (см. [README](README.md)).
- Перенос в облако: тот же образ и DAG.
  - Google Cloud: Cloud Composer, BigQuery через провайдер google.
  - AWS: MWAA, Redshift через провайдер amazon.
  - Свой Kubernetes: Helm-чарт Airflow с KubernetesExecutor.
- Kafka-события изменения заказа читает `ConsumeFromTopicOperator` в staging по расписанию либо запускают DAG через `AssetWatcher`. В POC Kafka не поднимали.

| Риск | Почему он приемлем |
|---|---|
| База метаданных Airflow — единая точка отказа: без неё не стартуют новые запуски | В облаке это управляемая БД с репликацией (Cloud SQL, RDS). Уже записанные данные в хранилищах не страдают, а упавший запуск перезапускается с нужного шага. |
| Кто-то начнёт гонять данные через XCom, и память и метабаза раздуются | Правило «XCom — только пути и метрики» закреплено в POC и в ревью DAG-ов. Нарушение видно по размеру XCom в UI. |
| Команде нужен Python | DAG — тонкий слой: порядок шагов и SQL. Логика обработки остаётся в SQL или Spark, а Java-сервисы можно звать из DAG через HTTP или `KubernetesPodOperator`. |
| Задержка запуска — секунды, а не миллисекунды | Задача пакетная: отчёт за день. Реакция на событие за миллисекунды здесь не нужна, для неё есть потоковая обработка. |
| Цена управляемого сервиса | Она заменяет поддержку своего планировщика, метабазы и воркеров. Для одного пайплайна в сутки достаточно минимальной конфигурации, при росте масштабируется воркерами. |

## Источники

- Airflow 3.4: [DAG и ветвления](https://airflow.apache.org/docs/apache-airflow/3.4.0/core-concepts/dags.html), [задачи, повторы и retry_policy](https://airflow.apache.org/docs/apache-airflow/3.4.0/core-concepts/tasks.html), [Assets](https://airflow.apache.org/docs/apache-airflow/3.4.0/authoring-and-scheduling/assets.html), [запуск по событию](https://airflow.apache.org/docs/apache-airflow/3.4.0/authoring-and-scheduling/event-scheduling.html), [колбэки](https://airflow.apache.org/docs/apache-airflow/3.4.0/administration-and-deployment/logging-monitoring/callbacks.html), [метрики](https://airflow.apache.org/docs/apache-airflow/3.4.0/administration-and-deployment/logging-monitoring/metrics.html), [executors](https://airflow.apache.org/docs/apache-airflow/3.4.0/core-concepts/executor/index.html)
- Провайдеры: [BigQuery](https://airflow.apache.org/docs/apache-airflow-providers-google/stable/operators/cloud/bigquery.html), [Redshift Data](https://airflow.apache.org/docs/apache-airflow-providers-amazon/stable/operators/redshift/redshift_data.html), [S3 → Redshift](https://airflow.apache.org/docs/apache-airflow-providers-amazon/stable/transfer/s3_to_redshift.html), [Kafka: операторы](https://airflow.apache.org/docs/apache-airflow-providers-apache-kafka/stable/operators/index.html) и [сенсоры](https://airflow.apache.org/docs/apache-airflow-providers-apache-kafka/stable/sensors.html), [Spark](https://airflow.apache.org/docs/apache-airflow-providers-apache-spark/stable/operators.html), [HTTP](https://airflow.apache.org/docs/apache-airflow-providers-http/stable/operators.html), [MessageQueueTrigger](https://airflow.apache.org/docs/apache-airflow-providers-common-messaging/stable/triggers.html), [SmtpNotifier](https://airflow.apache.org/docs/apache-airflow-providers-smtp/stable/notifications/smtp_notifier_howto_guide.html)
- Развёртывание: [docker-compose](https://airflow.apache.org/docs/apache-airflow/3.4.0/howto/docker-compose/index.html), [Helm-чарт](https://airflow.apache.org/docs/helm-chart/stable/index.html), [Cloud Composer](https://cloud.google.com/composer/docs/composer-3/composer-overview), [Amazon MWAA](https://docs.aws.amazon.com/mwaa/latest/userguide/what-is-mwaa.html)
- Альтернативы: [Spring Batch](https://docs.spring.io/spring-batch/reference/index.html), [конец open source SCDF](https://spring.io/blog/2025/04/21/spring-cloud-data-flow-commercial), [Kubernetes CronJob](https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/), [Spark](https://spark.apache.org/docs/latest/), [AWS Glue](https://docs.aws.amazon.com/glue/latest/dg/what-is-glue.html), [Step Functions](https://docs.aws.amazon.com/step-functions/latest/dg/welcome.html), [Dagster](https://docs.dagster.io/), [Prefect](https://docs.prefect.io/)
