# Задание 6. Трейсинг запросов: запуск загрузки по HTTP, trace id, span id и URI в логах, Jaeger и ELK

Сервис пакетной загрузки отчётов складов из заданий 4–5 теперь по умолчанию ничего не грузит при старте и запускает задание Spring Batch по запросу `POST /imports`. Клиент — скрипт bash с curl: он сам начинает трассу и передаёт её в заголовке W3C `traceparent`. Сервис продолжает трассу через Micrometer Tracing и мост OpenTelemetry.

Трасса видна в двух местах:
- **Логи.** JSON по Elastic Common Schema (ECS): в каждой строке вызова есть `trace.id`, `span.id`, `url.path` и `http.request.method`. Filebeat, Logstash и Elasticsearch из задания 5 везут строки клиента и сервиса в Kibana, где вызов находится по одному `trace.id`.
- **Jaeger.** Сервис отправляет спаны по OTLP, клиент — свой спан. В Jaeger трасса — одно дерево с длительностями: спан клиента → запрос сервиса → задание → шаги.

Обоснование и все варианты — в [ADR-008](ADR-008-tracing-and-client.md). Метрики, тревоги и сбор логов устроены как в задании 5 и здесь не повторяются: [README задания 5](https://github.com/rozhkovsvyat/msa-project-5/blob/task-5/task-5/results/README.md), [ADR-005 (метрики)](https://github.com/rozhkovsvyat/msa-project-5/blob/task-5/task-5/results/ADR-005-metrics.md), [ADR-006 (тревоги)](https://github.com/rozhkovsvyat/msa-project-5/blob/task-5/task-5/results/ADR-006-alerting.md), [ADR-007 (логи)](https://github.com/rozhkovsvyat/msa-project-5/blob/task-5/task-5/results/ADR-007-logging.md), [METRICS.md](https://github.com/rozhkovsvyat/msa-project-5/blob/task-5/task-5/results/METRICS.md) (ветка `task-5`, публикуется вместе со сдачей). Сервис взят из [задания 4](https://github.com/rozhkovsvyat/msa-project-5/tree/task-4) (ветка `task-4`), его архитектура — в [ADR-004](https://github.com/rozhkovsvyat/msa-project-5/blob/task-4/task-4/results/ADR-004-spring-batch-etl.md).

| Что | Где |
|---|---|
| Выбор трейсинга, Jaeger, API и клиента, формат логов, риски | [ADR-008](ADR-008-tracing-and-client.md) |
| Эндпоинт запуска | [ImportsController.java](batch-processing/src/main/java/com/example/batchprocessing/ImportsController.java) |
| Проверка `objectId` (та же, что в заданиях 4–5) | [ObjectIds.java](batch-processing/src/main/java/com/example/batchprocessing/ObjectIds.java) |
| URI и метод в логах | [RequestLogContextFilter.java](batch-processing/src/main/java/com/example/batchprocessing/RequestLogContextFilter.java) |
| Какие спаны уходят в Jaeger | [TracingConfiguration.java](batch-processing/src/main/java/com/example/batchprocessing/TracingConfiguration.java) |
| Трейсинг, отправка спанов, формат логов, режим по умолчанию | [build.gradle](batch-processing/build.gradle), [application.properties](batch-processing/src/main/resources/application.properties), режим cli — [application-cli.properties](batch-processing/src/main/resources/application-cli.properties) |
| Клиент | [client/import-client.sh](client/import-client.sh), [client/Dockerfile](client/Dockerfile) |
| Стенд: сервис, клиент, Jaeger, Prometheus, Alertmanager, Grafana, ELK | [batch-processing/docker-compose.yml](batch-processing/docker-compose.yml) |
| Дашборд Grafana с панелью ошибок `/imports` | [grafana/dashboards/batch-processing.json](batch-processing/grafana/dashboards/batch-processing.json) |
| Поля трассы в маппинге Elasticsearch | [elk-setup/component-batch-logs-mappings.json](batch-processing/elk-setup/component-batch-logs-mappings.json) |
| Сохранённый поиск Kibana «Трасса вызова: клиент и сервис» | [elk-setup/kibana-objects.ndjson](batch-processing/elk-setup/kibana-objects.ndjson) |
| Тесты задания 6 | [ImportsTracingLogTest](batch-processing/src/test/java/com/example/batchprocessing/ImportsTracingLogTest.java), [OtlpExportTest](batch-processing/src/test/java/com/example/batchprocessing/OtlpExportTest.java), [UnsampledTraceLogTest](batch-processing/src/test/java/com/example/batchprocessing/UnsampledTraceLogTest.java), [RequestLogContextFilterTest](batch-processing/src/test/java/com/example/batchprocessing/RequestLogContextFilterTest.java), [ImportsHttpMetersTest](batch-processing/src/test/java/com/example/batchprocessing/ImportsHttpMetersTest.java), [ImportOutcomeTest](batch-processing/src/test/java/com/example/batchprocessing/ImportOutcomeTest.java), [ObjectIdsTest](batch-processing/src/test/java/com/example/batchprocessing/ObjectIdsTest.java), [ImportServicePathTest](batch-processing/src/test/java/com/example/batchprocessing/ImportServicePathTest.java) |
| Сценарии | [run-scenarios.sh](batch-processing/run-scenarios.sh), вывод — [run-scenarios.log](batch-processing/run-scenarios.log), строки клиента и сервиса и спаны Jaeger по сценариям — [batch-processing/logs/](batch-processing/logs/) |
| Скриншоты | [screenshots/](screenshots/), список — ниже |

## Ответы на «Что нужно сделать»

### API запуска задачи

Режим `service` — режим по умолчанию (`product-import.mode=service`, веб-приложение на Tomcat). При старте сервис ничего не грузит и ждёт `POST /imports` с телом `{"objectId": "<склад>/<ГГГГ-ММ-ДД>_<смена>.csv"}`. Режим `cli` из задания 4 (загрузить один файл при старте и завершиться) включается только явным профилем Spring `cli` (сценарий 16).

Запрос синхронный: задание идёт в потоке запроса, ответ — итог загрузки и trace id. Ответ из прогона ([12](screenshots/12-terminal-imports-curl.png)):

```json
{"outcome":"ALREADY_LOADED","objectId":"wh-02/2026-12-04_1.csv","fileVersion":"sha256:20506f36…",
 "description":"эта версия файла уже загружена","detail":null,"traceId":"e321c1c0a1c8231d5e7603e28fd270da"}
```

`traceId` в ответе — тот же, что клиент передал в `traceparent`. Статус говорит, загружен ли файл:
- 200 — загружен или уже был;
- 404 — нет файла;
- 400 `BAD_NAME` — `objectId` не по правилам;
- 422 — ошибок в данных больше лимита или дата отчёта позже сегодняшней;
- по коду ещё 409 — файл загружает другой запуск, и 503 — временный сбой; в прогоне их не было.

Таблица — в [ADR-008, «Статусы ответа»](ADR-008-tracing-and-client.md#статусы-ответа). Push-подписка Pub/Sub по-прежнему ходит на `/pubsub/push` со своими статусами.

`objectId` проверяется одинаково для `/imports` и `/pubsub/push`, так же, как в заданиях 4–5. Он не пустой и не длиннее 512 символов. Сегменты состоят из латинских букв, цифр, «.», «_» и «-» и начинаются с буквы или цифры. Реальный путь файла (с раскрытыми символическими ссылками) должен остаться внутри каталога бакета. Так отсекаются `..`, `%2e%2e`, `\` и абсолютный путь.

### Клиент

[import-client.sh](client/import-client.sh):

1. проверяет, что есть `curl`, `jq` и `od`;
2. создаёт trace id и id своего спана из `/dev/urandom`, не из одних нулей, и собирает `traceparent: 00-<32 hex>-<16 hex>-01`;
3. пишет строку лога и вызывает `POST /imports`;
4. пишет вторую строку: статус HTTP, итог, длительность;
5. отправляет свой спан `POST /imports` в Jaeger по OTLP/HTTP JSON: тот же trace id и span id, время начала и конца, атрибуты `http.request.method`, `url.full`, `http.response.status_code`, статус ERROR при ошибке.

Отправка спана — best-effort. Если Jaeger недоступен, клиент пишет третью строку WARN «Спан клиента не отправлен в Jaeger», а код выхода не меняется (сценарий 15).

Коды выхода:

| Код | Когда |
|:-:|:-|
| 0 | файл загружен или уже был загружен |
| 1 | сервис ответил ошибкой |
| 2 | сервис недоступен |
| 3 | нет ответа за `TIMEOUT_SECONDS` (300 с). Клиент пишет ERROR «Нет ответа за N с, загрузка могла продолжиться — проверить по trace.id …»: задание идёт в потоке запроса и не прерывается от того, что клиент перестал ждать (сценарий 14) |
| 4 | нет `curl`, `jq` или `od` |

Если сервис ответил с другим trace id, клиент пишет WARN: значит, заголовок потерялся по дороге.

### Логирование с трейсингом: traceId, spanId, URI

Сервис пишет логи в формате ECS (`logging.structured.format.console=ecs`). Micrometer Tracing кладёт id в MDC, фильтр — путь и метод:

| Поле | Откуда |
|---|---|
| `trace.id` | из `traceparent` клиента; если заголовка нет — новый |
| `span.id` | спан запроса, задания или шага — где написана строка |
| `url.path` | путь запроса без строки запроса и без параметров пути после «;»: в них могут быть данные клиента |
| `http.request.method` | метод запроса |

В прогоне у вызова `wh-01/2026-11-30_1.csv` три спана сервиса:
- запрос — строки контроллера, `ImportService`, запуск задания, итог;
- задание — старт и шаги;
- шаг `applyStep` — применение отчёта.

У шага `loadStep` тоже свой спан. Его видно в строках об отклонённых строках (сценарий 3, [03](screenshots/03-kibana-trace-rejected-lines.png)) и в Jaeger. Все строки — с одним `trace.id`, общим с клиентом. Эти же `span.id` — у спанов в Jaeger (сценарий 1).

Выборка трасс на id в логе не влияет. При доле 0 `trace.id` и `span.id` в строках есть, это проверяет [UnsampledTraceLogTest](batch-processing/src/test/java/com/example/batchprocessing/UnsampledTraceLogTest.java). Доля решает, записывать ли спан и отправлять ли его в Jaeger. На стенде стоит 100 %.

### Чем делать трейсинг

Micrometer Tracing и мост OpenTelemetry (решение владельца 07.12.2026). Он родной для Spring Boot 3 и сам читает `traceparent`. Spring Batch 5 даёт спаны задания и шагов. OpenTelemetry — открытый стандарт. Сравнение с Brave, агентом OpenTelemetry, своим `X-Request-Id` и Spring Cloud Sleuth — в [ADR-008](ADR-008-tracing-and-client.md#чем-делать-трейсинг).

Спаны хранит и показывает Jaeger, как в уроке «Трейсинг». Взят Jaeger v2 (`jaegertracing/jaeger:2.23.0`) с хранилищем в памяти. Сервис отправляет спаны по OTLP HTTP: зависимость `io.opentelemetry:opentelemetry-exporter-otlp` и свойство Spring Boot 3.5 `management.otlp.tracing.endpoint=http://jaeger:4318/v1/traces`, в compose — переменная `MANAGEMENT_OTLP_TRACING_ENDPOINT`.

Почему не `all-in-one` v1 и не экспортёр jaeger.thrift из урока, почему логи и Jaeger вместе, а не только логи — в [ADR-008](ADR-008-tracing-and-client.md#только-логи-или-логи-и-jaeger).

Спаны проверки здоровья (`/ready` каждые 2 с) и сбора метрик (`/actuator/prometheus`) в Jaeger не отправляются, чтобы не заслонять вызовы клиентов. Метрики этих путей и id в логе остаются.

### Отображение логов в ELK

Стек из задания 5. Filebeat читает логи контейнеров с меткой `co.elastic.logs/enabled=true`, теперь эта метка есть у сервиса и у клиента. Logstash разбирает JSON и раскладывает строки по потокам `batch-app` и `batch-errors`. Elasticsearch хранит их с явным маппингом: поля трассы — `keyword`, код ответа — `long`. В Kibana представление данных `batch-*` охватывает оба потока. Поэтому поиск по `trace.id` находит строки клиента и сервиса, в каком бы потоке они ни лежали. Сохранённый поиск «Трасса вызова: клиент и сервис (задание 6)» открывает нужные колонки.

Один и тот же `trace.id` сценария 1 (`3378bd7f9b243f8a5053f83ea6aa9a25`) — в Kibana на [01](screenshots/01-kibana-trace-client-and-service.png) и в Jaeger на [18](screenshots/18-jaeger-trace-tree.png). Kibana показывает, что писали клиент и сервис, а Jaeger — где ушло время.

### Ошибки `/imports` на дашборде

На дашборде задания 5 в ряду RED новая панель «Errors — ответы POST /imports с ошибкой» ([16](screenshots/16-grafana-imports-errors.png)). Она считает `http_server_requests_seconds_count{uri="/imports"}` двумя рядами:
- **4xx — отказ по запросу или данным**: 400, 404, 409, 422. Это бизнес-исход, а не ошибка сервиса: сервис отработал верно, исправлять файл или запрос должен отправитель;
- **5xx — сбой сервиса**: 503 и любые другие 5xx.

Ряды 400, 404, 409, 422 и 503 создаются при старте с нулём, поэтому виден и первый отказ после рестарта. Это проверяют [ImportsHttpMetersTest](batch-processing/src/test/java/com/example/batchprocessing/ImportsHttpMetersTest.java) и сценарий 10. Панель ошибок push-запросов Pub/Sub осталась.

## Стенд

### Как запустить

Нужны Docker Compose и bash (на Windows — Git Bash). Из каталога `batch-processing`:

```bash
cp .env.example .env                                              # пароли стенда; .env в git не попадает
docker compose down -v && docker compose up -d --build            # чистый стенд: сервис, PostgreSQL, Jaeger, Prometheus, Alertmanager, Grafana, ELK
docker compose --profile client build client
docker compose --profile client run client wh-01/2026-11-30_1.csv # клиент; trace.id — в его строках
./run-scenarios.sh 2>&1 | tee run-scenarios.log                   # все сценарии на чистом стенде; trace.id для Kibana и Jaeger — в logs/traces.env
docker compose --profile client stop                              # остановить стенд (down -v — ещё и удалить данные)
```

Порты — только на 127.0.0.1:

| Что | Адрес |
|---|---|
| Сервис загрузки (`POST /imports`, `/pubsub/push`, `/actuator/prometheus`) | http://localhost:18080 |
| Jaeger UI | http://localhost:16686 |
| Kibana | http://localhost:15601 |
| Elasticsearch | http://localhost:19200 |
| Grafana | http://localhost:13000 |
| Prometheus (основной) и агент | http://localhost:19090, http://localhost:19091 |
| Alertmanager, Mailpit | http://localhost:19093, http://localhost:18025 |

Приём спанов Jaeger (4318) наружу не открыт: сервис и клиент отправляют их внутри сети compose. Jaeger хранит трассы в памяти, после перезапуска контейнера они пропадают.

Клиент запускается без `--rm`, `run-scenarios.sh` удаляет его контейнеры в конце прогона. С `--rm` строки тоже доходят до Elasticsearch: Filebeat ищет новые файлы раз в секунду и дочитывает удалённые. Это проверено в задании 5.

Режим cli: `docker compose --profile cli run --rm app --inputFile=file:/data/<склад>/<ГГГГ-ММ-ДД>_<смена>.csv`. Сервис `app` — тот же образ с `SPRING_PROFILES_ACTIVE=cli`, `loader` при этом остаётся в режиме service (сценарий 16).

## Сценарии

Прогон 08.12.2026, 10:41–10:47 по Москве (UTC+3), на чистом стенде (`down -v`, `up -d --build`). Вывод — [run-scenarios.log](batch-processing/run-scenarios.log), итог «проверок не прошло — 0». В первой строке лога — время UTC и местное.

Для каждого вызова клиента (сценарии 1–7, 13 и 15) скрипт проверяет:
- код выхода клиента;
- что у сервиса тот же `trace.id`, что у клиента;
- что в Elasticsearch столько же строк этой трассы, сколько в выводе контейнеров клиента и сервиса;
- поля из таблицы ниже.

| № | Что проверяем | Результат |
|:-:|:-|:-|
| 1 | Успешная загрузка: клиент создаёт `traceparent`, сервис продолжает трассу | HTTP 200, `COMPLETED`, код клиента 0. 13 строк сервиса с `trace.id` клиента, 3 разных `span.id`, `url.path=/imports`, метод POST. В Elasticsearch 15 строк трассы: 2 клиента и 13 сервиса. В Jaeger трасса из 5 спанов (API `/api/v3/traces/<trace.id>`): корень — спан клиента с его `span.id`, под ним запрос сервиса, задание и шаги `load-step` и `apply-step`. `span.id` запроса и задания — те же, что в логе |
| 2 | Тот же файл ещё раз | HTTP 200, `ALREADY_LOADED`, код 0, новый `trace.id`. Задание не запускалось: 4 строки сервиса, один спан запроса |
| 3 | 5 ошибочных строк из 9 при лимите 10 | HTTP 200, `COMPLETED`, код 0. 18 строк сервиса, 4 спана. 5 строк WARN об отклонённых строках — со спаном `loadStep`, все в потоке `batch-errors` |
| 4 | 12 ошибочных строк | HTTP 422 (Pub/Sub получил бы 200), `DATA_ERROR`, код клиента 1. 23 строки сервиса: 11 WARN, 2 ERROR, 10 INFO. Строка ERROR клиента — в `batch-errors`. В строке итога Logstash проставил `event.outcome=failure`, в ней `import.api_status=422`. Итог и «Загрузка FAILED» пишутся с уровнем INFO, но тоже лежат в `batch-errors`: там все 16 строк трассы уровня WARN, ERROR и неуспешных итогов |
| 5 | Файла нет | HTTP 404, `FILE_NOT_FOUND`, код 1, 3 строки сервиса |
| 6 | Дата отчёта 2099-01-01 | HTTP 422, `FUTURE_DATE`, код 1, загрузка не начата, 3 строки сервиса |
| 7 | `objectId` = `../etc/passwd` | HTTP 400, `BAD_NAME`, код 1, загрузка не начата, 1 строка сервиса с `trace.id` клиента |
| 8 | curl без `traceparent` и со строкой запроса `?token=secret` | Сервис начал свою трассу и вернул её id в ответе, 13 строк с этим id |
| 9 | Push-запрос Pub/Sub на `/pubsub/push` | HTTP 200, своя трасса, `url.path=/pubsub/push` в 12 строках |
| 10 | Метрики задания 5 видят новый эндпоинт | В основном Prometheus `http_server_requests_seconds_count{uri="/imports"}`: 200 — 4, 400 — 1, 404 — 1, 422 — 2, ряды 409 и 503 — с нулём. Таймер `spring_batch_job_seconds_count`: COMPLETED — 4, FAILED — 1. Таймеры шагов: `loadStep` COMPLETED — 4, FAILED — 1, `applyStep` COMPLETED — 4, ряд FAILED есть с нулём |
| 11 | Сервис остановлен | Клиент пишет ERROR «Сервис загрузки недоступен» со своим `trace.id`, код выхода 2. В Elasticsearch 2 строки этой трассы, обе от клиента. В Jaeger трасса из одного спана клиента со статусом ERROR |
| 12 | `POST /imports;token=secret` — данные клиента в параметре пути | HTTP 200, `ALREADY_LOADED`. Во всех 4 строках сервиса `url.path=/imports`, в Elasticsearch те же 4 строки |
| 13 | `objectId` = `%2e%2e/%2e%2e/tmp/wh-01/2026-11-30_1.csv` | Клиент: HTTP 400, `BAD_NAME`, код 1. У сервиса одна строка — отказ, файл не открывался. Push-запрос с тем же `objectId` — HTTP 400 |
| 14 | Клиент ждёт 3 с, а файл на 400 000 строк грузится дольше | Код выхода 3, ERROR «Нет ответа за 3 с, загрузка могла продолжиться — проверить по trace.id 1dccd8f9…». Сервис догрузил файл: строка итога `COMPLETED` с тем же `trace.id` появилась через 93 с после выхода клиента. Всего 13 строк сервиса, итог есть и в Elasticsearch |
| 15 | Jaeger недоступен для клиента (`OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` на несуществующий адрес) | HTTP 200, `ALREADY_LOADED`, код 0. Третья строка клиента — WARN «Спан клиента не отправлен в Jaeger». В Elasticsearch 7 строк трассы: 3 клиента и 4 сервиса. Спаны сервиса этой трассы в Jaeger есть, спана клиента нет |
| 16 | Режим cli: `docker compose --profile cli run app --inputFile=file:/data/wh-01/2026-12-02_1.csv` | Профиль cli, веб-сервер не запускался, задание запущено при старте, «Загрузка COMPLETED», код выхода 0. Из 22 строк 7 — с `trace.id` и `span.id`: старт задания, шаги, применение отчёта. Строки старта приложения, итога и «Загрузка COMPLETED» идут без id: в режиме cli нет спана запроса, а спан задания к ним ещё не открыт или уже закрыт. В Elasticsearch те же 7 строк. В Jaeger трасса из 3 спанов: задание — корень, под ним шаги. После этого `loader` ответил на `POST /imports` того же файла HTTP 200 `ALREADY_LOADED`: он остался в режиме service |

В конце прогона проверено:
- `logstash --config.test_and_exit` для конвейера стенда — Configuration OK;
- строк о `spring.batch.job.active` в логе сервиса — 0;
- слова `secret` нет ни в выводе сервиса, ни в Elasticsearch, в том числе по запросу `url.path:*secret*` (сценарии 8 и 12);
- в `batch-app` нет строк WARN, ERROR и неуспешных итогов;
- сервисы в Jaeger — `batch-processing`, `import-client` и `jaeger`. Последний — собственные трассы Jaeger во встроенной конфигурации;
- спаны `batch-processing` в Jaeger — `http post /imports`, `http post /pubsub/push`, `import-product-job`, `load-step`, `apply-step`. Спанов `/ready` и `/actuator` нет, хотя проверка здоровья ходит на `/ready` каждые 2 с;
- все контейнеры healthy, в том числе Filebeat с проверкой по HTTP и Jaeger; ни один не упал от нехватки памяти и не перезапускался;
- память по `docker stats` после сценариев: Grafana 346 из 448 МиБ (77 %), Elasticsearch 1,23 из 1,5 ГиБ (82 %), Logstash 622 из 768 МиБ (81 %), PostgreSQL 185 из 256 МиБ (72 %), Jaeger 18 из 256 МиБ (7 %). После скриншотов Grafana — 391 МиБ (87 %);
- строк в Elasticsearch за прогон: сервис — 177 (146 в `batch-app`, 31 в `batch-errors`), клиент — 23 (15 и 8).

Ещё проверено:
- Тесты Gradle: 79 из 79 ([build.log](batch-processing/logs/build.log)). Образ сервиса собирается `./gradlew build` внутри Docker, тесты идут и там.
- `promtool check rules` и `promtool test rules`, `amtool check-config` — SUCCESS ([promtool-amtool.log](batch-processing/logs/promtool-amtool.log)). Правила и 13 тестов тревог — из задания 5.
- Если Jaeger недоступен и сервису, загрузка идёт как обычно. Отправка спанов асинхронная, в логе сервиса появляется строка ERROR `HttpExporter` «Failed to export spans … timeout» — по одной на пачку спанов. Это проверено отдельным запуском `loader` без Jaeger, не в `run-scenarios.sh`.

## Скриншоты

Скриншоты стенда сняты в прогоне 08.12.2026, 10:41–10:50 по Москве. 13 собран из [build.log](batch-processing/logs/build.log) и [promtool-amtool.log](batch-processing/logs/promtool-amtool.log).

| № | Что видно |
|:-:|:-|
| [01](screenshots/01-kibana-trace-client-and-service.png) | Kibana Discover, сохранённый поиск «Трасса вызова», фильтр по `trace.id` сценария 1 (`3378bd7f…`, та же трасса — в Jaeger на 18). 15 строк: клиент (`import-client`) и сервис (`batch-processing`), колонки `service.name`, `trace.id`, `span.id`, `url.path`, `http.request.method`, `log.level`, `message` |
| [02](screenshots/02-kibana-trace-spans.png) | Та же трасса, только сервис: `span.id` и логгер. Строки контроллера и запуска идут со спаном запроса, строки шагов — со спаном задания, применение отчёта — со спаном шага `applyStep` |
| [03](screenshots/03-kibana-trace-rejected-lines.png) | Сценарий 3: строки WARN об отклонённых строках с тем же `trace.id` в потоке `batch-errors`, спан шага `loadStep` |
| [04](screenshots/04-kibana-trace-data-error.png) | Сценарий 4 (`DATA_ERROR`): 16 строк одной трассы, все в `batch-errors`. WARN об отклонённых строках, ERROR сервиса, строки уровня INFO «Загрузка FAILED» и «Итог по файлу», ERROR клиента |
| [05](screenshots/05-kibana-document-fields.png) | Одна строка сервиса целиком: `trace.id`, `span.id`, `url.path`, `http.request.method`, `log.logger`, контейнер |
| [06](screenshots/06-kibana-client-only-service-down.png) | Сценарий 11: сервис остановлен, в трассе только строки клиента, вторая — ERROR |
| [07](screenshots/07-kibana-all-traces-imports.png) | Итоговые строки клиента со статусом HTTP: у каждого вызова свой `trace.id`, код ответа и итог |
| [08](screenshots/08-grafana-red-rate.png) | Дашборд Grafana из задания 5, частота запросов по маршрутам за время прогона |
| [09](screenshots/09-grafana-red-errors.png) | Панель «Errors» задания 5 считает итоги, на которые push ответил бы не 2xx, по `import_outcomes_total`. Столбики — `FUTURE_DATE` из сценария 6. `BAD_NAME` из сценариев 7 и 13 сюда не попадает: неверный `objectId` в `/imports` отклоняет контроллер до `ImportService`, и счётчик итогов не растёт. Красная область — тревога `ImportJobFailed`: задание упало в сценарии 4 |
| [10](screenshots/10-grafana-red-duration.png) | Время ответа: p95 и среднее по маршрутам |
| [11](screenshots/11-terminal-scenario1-client-and-service.png) | Сценарий 1 в терминале: строки клиента с `traceparent`, строки сервиса с тем же `trace.id` и та же трасса из API Jaeger — 5 спанов с родителями и длительностями |
| [12](screenshots/12-terminal-imports-curl.png) | `POST /imports` вручную через curl с `traceparent`: ответ с тем же `traceId` и строки сервиса этой трассы |
| [13](screenshots/13-terminal-tests-promtool.png) | Тесты Gradle (79, из [build.log](batch-processing/logs/build.log)) и проверки promtool и amtool |
| [14](screenshots/14-terminal-scenarios-summary.png) | Сводка `run-scenarios.sh`: заголовки сценариев и все проверки OK |
| [15](screenshots/15-terminal-service-down-and-es.png) | Сценарий 11 и итог прогона: Logstash, `spring.batch.job.active`, `secret`, память контейнеров, строки в Elasticsearch, сервисы и спаны в Jaeger |
| [16](screenshots/16-grafana-imports-errors.png) | Новая панель «Errors — ответы POST /imports с ошибкой»: столбики 4xx — сценарии 4–7 и 13, ряд 5xx — с нулём. Красная область — та же тревога `ImportJobFailed` после сценария 4 |
| [17](screenshots/17-jaeger-search-import-client.png) | Jaeger, поиск по сервису `import-client`: 10 трасс вызовов клиента, в каждой спаны двух сервисов, колонки с числом спанов, ошибками и длительностью. Трасса сценария 11 — только спан клиента, сценария 14 — 1,6 мин: клиент ушёл через 3 с, а сервис догружал файл |
| [18](screenshots/18-jaeger-trace-tree.png) | Jaeger, трасса сценария 1 по полному `trace.id` (`3378bd7f9b243f8a5053f83ea6aa9a25`, как в Kibana на 01). Дерево с длительностями: `import-client` 755 мс → `http post /imports` 678 мс → `import-product-job` 457 мс → `load-step` 220 мс и `apply-step` 46 мс |
| [19](screenshots/19-jaeger-client-span-attributes.png) | Тот же спан клиента раскрыт: атрибуты `http.request.method`, `http.response.status_code`, `url.full`, `import.object_id`, `import.outcome`, ресурс `service.name=import-client`, его `span.id` |
| [20](screenshots/20-terminal-jaeger-down-and-cli.png) | Сценарии 15 (Jaeger недоступен клиенту) и 16 (режим cli) в терминале |

## Что изменилось относительно задания 5

| Файл | Изменение |
|---|---|
| `build.gradle` | `micrometer-tracing-bridge-otel` и `opentelemetry-exporter-otlp` |
| `application.properties`, `application-cli.properties` | Режим по умолчанию — `service`, веб-приложение. Режим `cli` — только профилем `cli`. Переименование `traceId`/`spanId` в `trace.id`/`span.id`, выборка трасс 100 % |
| `ImportJobRunner` | включается только при `product-import.mode=cli`, без `matchIfMissing` |
| `BatchConfiguration` | как в задании 5 после ревью: своего бина `BatchObservabilityBeanPostProcessor` нет, его регистрирует автонастройка actuator; фильтр метров убирает дубль `spring.batch.job.active` |
| `ImportOutcome` | второй статус ответа `apiStatus` — для `/imports` |
| `ImportService` | строка итога пишет оба статуса и поле `import.api_status` |
| `ObjectIds` | как в заданиях 4–5 после ревью, теперь и для `/imports` |
| `ImportsController`, `RequestLogContextFilter` | новые; путь в `url.path` — без строки запроса и без параметров после «;». Контроллер при старте создаёт с нулём ряды ответов с ошибкой (`ImportMetrics.importsHttpTimer`) |
| `TracingConfiguration` | новый: спаны `/ready` и `/actuator` в Jaeger не отправляются |
| `docker-compose.yml` | проект `msa5-task6`, Jaeger v2, адрес приёма спанов у сервиса и клиента, клиент с меткой для Filebeat и ротацией логов, `SPRING_PROFILES_ACTIVE=cli` только у `app`, лимит Grafana 448 МиБ (решение владельца 08.12.2026, в задании 5 тоже) |
| `grafana/dashboards/batch-processing.json` | панель «Errors — ответы POST /imports с ошибкой» (4xx и 5xx) в ряду RED |
| `filebeat/filebeat.yml` | как в задании 5: HTTP для проверки здоровья, поиск файлов раз в секунду, дочитывание удалённых файлов |
| `elk-setup/` | в маппинге `import.api_status` и `url.full`, сохранённый поиск «Трасса вызова» |
| `data/wh-03/2026-12-05_1.csv` | отчёт с 12 ошибочными строками для сценария 4 |
| `run-scenarios.sh` | 16 сценариев задания 6 на полном стенде вместо сценариев задания 5, проверки трасс в Jaeger |

## Ограничения

- Jaeger хранит трассы в памяти: после перезапуска контейнера они пропадают. Для облака — Cloud Trace по тому же OTLP или Jaeger с постоянным хранилищем (ADR-008, «Следующие шаги»).
- У push-запроса Pub/Sub своя трасса: контекст от отправителя файла не передаётся. Как его передать — ADR-008, «Следующие шаги».
- Grafana после скриншотов занимает 87 % лимита 448 МиБ.
