# Задание 6. Трейсинг запросов: запуск загрузки по HTTP, trace id, span id и URI в логах, Jaeger и ELK

Сервис пакетной загрузки отчётов складов из заданий 4–5 теперь по умолчанию ничего не грузит при старте и запускает задание Spring Batch по запросу `POST /imports`. Клиент — скрипт bash с curl: он сам начинает трассу и передаёт её в заголовке W3C `traceparent`. Сервис продолжает трассу через Micrometer Tracing и мост OpenTelemetry.

Трасса видна в двух местах:
- **Логи.** JSON по Elastic Common Schema (ECS): в каждой строке вызова есть `trace.id`, `span.id`, `url.path` и `http.request.method`. Filebeat, Logstash и Elasticsearch из задания 5 везут строки клиента и сервиса в Kibana, где вызов находится по одному `trace.id`.
- **Jaeger.** Сервис отправляет спаны по OTLP, клиент — свой спан. В Jaeger трасса — одно дерево с длительностями: спан клиента → запрос сервиса → задание → шаги.

Обоснование и все варианты — в [ADR-008](ADR-008-tracing-and-client.md). Метрики, тревоги и сбор логов описаны в задании 5 и здесь не повторяются: [README задания 5](../../task-5/results/README.md), [ADR-005 (метрики)](../../task-5/results/ADR-005-metrics.md), [ADR-006 (тревоги)](../../task-5/results/ADR-006-alerting.md), [ADR-007 (логи)](../../task-5/results/ADR-007-logging.md), [METRICS.md](../../task-5/results/METRICS.md). Стек тревог и его тесты перенесены из задания 5 без изменений. Сервис взят из [задания 4](../../task-4/results/README.md), его архитектура — в [ADR-004](../../task-4/results/ADR-004-spring-batch-etl.md).

| Что | Где |
|---|---|
| Контейнеры и связи задания 6 (C4) | [c4-container-to-be.png](c4-container-to-be.png), исходник [c4-container-to-be.puml](c4-container-to-be.puml) |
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
 "description":"эта версия файла уже загружена","detail":null,"traceId":"7cbf9321aefade1256f50b1f882f931e"}
```

`traceId` в ответе — тот же, что клиент передал в `traceparent`. Статус говорит, загружен ли файл: 200 — загружен или уже был, 404 — нет файла, 400 — `objectId` не по правилам, 422 — ошибок в данных больше лимита или дата отчёта позже сегодняшней; ещё 409 (файл загружает другой запуск) и 503 (временный сбой) в прогоне не встречались. Полная таблица статусов вместе со статусами Pub/Sub — в [ADR-008, «Статусы ответа»](ADR-008-tracing-and-client.md#статусы-ответа). Push-подписка Pub/Sub по-прежнему ходит на `/pubsub/push` со своими статусами.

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
| 64 | клиент запущен без `objectId`: подсказка в stderr, вызова нет |

Если сервис ответил с другим trace id, клиент пишет WARN: значит, заголовок потерялся по дороге.

### Логирование с трейсингом: traceId, spanId, URI

Сервис пишет логи в формате ECS (`logging.structured.format.console=ecs`). Micrometer Tracing кладёт id в MDC, фильтр — путь и метод:

| Поле | Откуда |
|---|---|
| `trace.id` | из `traceparent` клиента; если заголовка нет — новый |
| `span.id` | спан запроса, задания или шага — где написана строка |
| `url.path` | путь запроса без строки запроса и без параметров пути после «;»: в них могут быть данные клиента |
| `http.request.method` | метод запроса |

В прогоне у вызова `wh-01/2026-11-30_1.csv` трасса из пяти спанов: спан клиента и четыре спана сервиса — запрос, задание и шаги `loadStep` и `applyStep`. В строках лога этого вызова три разных `span.id` сервиса: запроса, задания и шага `applyStep`. Спан `loadStep` в Jaeger есть всегда, а строк INFO при нём нет: они пишутся только об отклонённых строках (сценарий 3, [03](screenshots/03-kibana-trace-rejected-lines.png)). Все строки — с одним `trace.id`, общим с клиентом; `span.id` запроса и задания из лога совпадают со спанами в Jaeger (сценарий 1, дамп API — [logs/s1-jaeger.txt](batch-processing/logs/s1-jaeger.txt)).

Выборка трасс на id в логе не влияет. При доле 0 `trace.id` и `span.id` в строках есть, это проверяет [UnsampledTraceLogTest](batch-processing/src/test/java/com/example/batchprocessing/UnsampledTraceLogTest.java). Доля решает, записывать ли спан и отправлять ли его в Jaeger. На стенде стоит 100 %.

### Чем делать трейсинг

Micrometer Tracing и мост OpenTelemetry: родной для Spring Boot 3, сам читает `traceparent`, а Spring Batch 5 даёт спаны задания и шагов. Спаны хранит и показывает Jaeger v2 (`jaegertracing/jaeger:2.23.0`) с хранилищем в памяти, как в уроке «Трейсинг»; сервис отправляет их по OTLP HTTP (зависимость `io.opentelemetry:opentelemetry-exporter-otlp` и свойство Spring Boot 3.5 `management.otlp.tracing.endpoint`, в compose — переменная `MANAGEMENT_OTLP_TRACING_ENDPOINT`). Сравнение с Brave, агентом OpenTelemetry, своим `X-Request-Id` и Spring Cloud Sleuth, а также выбор версии Jaeger — в [ADR-008](ADR-008-tracing-and-client.md#чем-делать-трейсинг).

Спаны проверки здоровья (`/ready` каждые 2 с) и сбора метрик (`/actuator/prometheus`) в Jaeger не отправляются, чтобы не заслонять вызовы клиентов. Метрики этих путей и id в логе остаются.

### Отображение логов в ELK

Стек из задания 5. Filebeat читает логи контейнеров с меткой `co.elastic.logs/enabled=true`, теперь эта метка есть у сервиса и у клиента. Logstash разбирает JSON и раскладывает строки по потокам `batch-app` и `batch-errors`. Elasticsearch хранит их с явным маппингом: поля трассы — `keyword`, код ответа — `long`. В Kibana представление данных `batch-*` охватывает оба потока. Поэтому поиск по `trace.id` находит строки клиента и сервиса, в каком бы потоке они ни лежали. Сохранённый поиск «Трасса вызова: клиент и сервис (задание 6)» открывает нужные колонки.

Один и тот же `trace.id` сценария 1 (`e71bfa7fcf9aebd8dc38c36ce05fabe0`) — в Kibana на [01](screenshots/01-kibana-trace-client-and-service.png) и в Jaeger на [18](screenshots/18-jaeger-trace-tree.png). Kibana показывает, что писали клиент и сервис, а Jaeger — где ушло время.

### Ошибки `/imports` на дашборде

На дашборде задания 5 в ряду RED новая панель «Errors — ответы POST /imports с ошибкой» ([16](screenshots/16-grafana-imports-errors.png)): ряд 4xx (400, 404, 409, 422) — отказ по запросу или данным, ряд 5xx — сбой сервиса. Ряды создаются при старте с нулём, поэтому виден и первый отказ после рестарта ([ImportsHttpMetersTest](batch-processing/src/test/java/com/example/batchprocessing/ImportsHttpMetersTest.java), сценарий 10). Панель ошибок push-запросов Pub/Sub осталась.

## Стенд

![C4, контейнеры: загрузка отчёта по HTTP-запросу клиента, трейсинг в Jaeger, логи в ELK, метрики из задания 5](c4-container-to-be.png)

Контейнеры и связи задания 6 — на схеме [c4-container-to-be.png](c4-container-to-be.png) (исходник [c4-container-to-be.puml](c4-container-to-be.puml)): клиент начинает трассу и передаёт её в `traceparent`, сервис продолжает её спанами запроса, задания и шагов, оба отправляют спаны в Jaeger по OTLP, а строки клиента и сервиса через Filebeat и Logstash попадают в Elasticsearch. Метрики, тревоги, Jaeger и стек ELK — одна граница наблюдаемости; из задания 5 пришло всё, кроме Jaeger; доработаны панель ответов `/imports` в Grafana, два поля в маппинге Elasticsearch и сохранённый поиск в Kibana. Путь вызова по шагам — в ADR-008, раздел «Решение».

### Как запустить

Нужны Docker Compose и bash (на Windows — Git Bash). Из каталога `batch-processing`:

```bash
cp .env.example .env                                              # пароли стенда; .env в git не попадает
docker compose down -v && docker compose up -d --build            # чистый стенд: сервис, PostgreSQL, Jaeger, Prometheus, Alertmanager, Grafana, ELK
docker compose --profile client build client
docker compose --profile client run client wh-01/2026-11-30_1.csv # клиент; trace.id — в его строках
./run-scenarios.sh 2>&1 | tee run-scenarios.log                   # все сценарии на чистом стенде; trace.id для Kibana и Jaeger — в logs/traces.env
docker compose --profile client stop                              # остановить стенд
docker compose down -v                                            # удалить стенд вместе с данными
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

Порты хоста те же, что в задании 5, плюс 16686 у Jaeger: два стенда одновременно не поднять. Приём спанов Jaeger (4318) наружу не открыт: сервис и клиент отправляют их внутри сети compose. Jaeger хранит трассы в памяти, после перезапуска контейнера они пропадают.

Клиент запускается без `--rm`: файл лога живёт до конца прогона, а разовые контейнеры клиента и режима cli удаляет `run-scenarios.sh`. С `--rm` Docker удаляет файл лога сразу после выхода контейнера, и строки дойдут до Elasticsearch, только если Filebeat успел открыть файл: поиск новых файлов раз в секунду и дочитывание удалённого настроены в [filebeat.yml](batch-processing/filebeat/filebeat.yml); на стенде задания 6 этот вариант не проверялся.

Режим cli: `docker compose --profile cli run --rm app --inputFile=file:/data/<склад>/<ГГГГ-ММ-ДД>_<смена>.csv`. Сервис `app` — тот же образ с `SPRING_PROFILES_ACTIVE=cli`, `loader` при этом остаётся в режиме service (сценарий 16). В `run-scenarios.sh` сценарий 16 запускает тот же контейнер именованным, без `--rm`: строки нужны после выхода контейнера; оба варианта рабочие.

## Сценарии

Прогон 14.12.2026, 00:28–00:34 по Москве (UTC+3), на чистом стенде (`down -v`, `up -d --build`). Вывод — [run-scenarios.log](batch-processing/run-scenarios.log), итог «проверок не прошло — 0». В первой строке лога — время UTC и местное. Счётчики строк, span.id и длительности каждого сценария — в логе и в [batch-processing/logs/](batch-processing/logs/).

Для каждого вызова клиента (сценарии 1–7, 13 и 15) скрипт проверяет:
- код выхода клиента;
- что у сервиса тот же `trace.id`, что у клиента;
- что в Elasticsearch столько же строк этой трассы, сколько в выводе контейнеров клиента и сервиса;
- поля из таблицы ниже.

| № | Что проверяем | Результат |
|:-:|:-|:-|
| 1 | Успешная загрузка: клиент создаёт `traceparent`, сервис продолжает трассу | HTTP 200, `COMPLETED`, код 0; 13 строк сервиса с `trace.id` клиента. В Jaeger трасса из 5 спанов: корень — спан клиента, под ним запрос, задание и оба шага ([18](screenshots/18-jaeger-trace-tree.png)) |
| 2 | Тот же файл ещё раз | HTTP 200, `ALREADY_LOADED`, код 0, новый `trace.id`; задание не запускалось |
| 3 | 5 ошибочных строк из 9 при лимите 10 | HTTP 200, `COMPLETED`, код 0; строки WARN об отклонённых строках — со спаном `loadStep`, все в `batch-errors` ([03](screenshots/03-kibana-trace-rejected-lines.png)) |
| 4 | 12 ошибочных строк | HTTP 422 (Pub/Sub получил бы 200), `DATA_ERROR`, код 1; все 16 строк трассы уровня WARN, ERROR и неуспешных итогов — в `batch-errors` ([04](screenshots/04-kibana-trace-data-error.png)) |
| 5 | Файла нет | HTTP 404, `FILE_NOT_FOUND`, код 1. В строке итога сервиса статус для Pub/Sub — 400 (`import.http_status`), как в задании 4: push-подписка такой ответ не считает подтверждением |
| 6 | Дата отчёта 2099-01-01 | HTTP 422, `FUTURE_DATE`, код 1, загрузка не начата |
| 7 | `objectId` = `../etc/passwd` | HTTP 400, `BAD_NAME`, код 1, загрузка не начата |
| 8 | curl без `traceparent` и со строкой запроса `?token=secret` | Сервис начал свою трассу и вернул её id в ответе; слова `secret` в логе нет |
| 9 | Push-запрос Pub/Sub на `/pubsub/push` | HTTP 200, своя трасса, `url.path=/pubsub/push` |
| 10 | Метрики задания 5 видят новый эндпоинт | В основном Prometheus счётчики `/imports` по статусам и таймеры задания и шагов, ряды 409 и 503 — с нулём |
| 11 | Сервис остановлен | Код выхода 2, ERROR клиента со своим `trace.id`; в Jaeger трасса из одного спана клиента со статусом ERROR ([06](screenshots/06-kibana-client-only-service-down.png)) |
| 12 | `POST /imports;token=secret` — данные клиента в параметре пути | HTTP 200, `ALREADY_LOADED`; во всех строках сервиса `url.path=/imports` |
| 13 | `objectId` = `%2e%2e/%2e%2e/tmp/wh-01/2026-11-30_1.csv` | HTTP 400, `BAD_NAME`, код 1; у сервиса одна строка — отказ, файл не открывался; push с тем же `objectId` — тоже 400 |
| 14 | Клиент ждёт 3 с, а файл на 400 000 строк грузится дольше | Код выхода 3 и ERROR «загрузка могла продолжиться»; сервис догрузил файл и написал итог с тем же `trace.id` через 94 с после выхода клиента |
| 15 | Jaeger недоступен для клиента (`OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` на несуществующий адрес) | HTTP 200, код 0, третья строка клиента — WARN «Спан клиента не отправлен в Jaeger»; спаны сервиса в Jaeger есть, спана клиента нет |
| 16 | Режим cli: `docker compose --profile cli run app --inputFile=file:/data/wh-01/2026-12-02_1.csv` | Код выхода 0, строки задания с `trace.id` и `span.id`, трасса задания в Jaeger из 3 спанов; после этого `loader` ответил на `POST /imports` того же файла HTTP 200: он остался в режиме service |

В конце прогона проверено (проверки в `run-scenarios.sh`):
- `logstash --config.test_and_exit` для конвейера стенда — Configuration OK;
- строк о `spring.batch.job.active` в логе сервиса — 0;
- слова `secret` нет ни в выводе сервиса, ни в Elasticsearch, в том числе по запросу `url.path:*secret*` (сценарии 8 и 12);
- в `batch-app` нет строк WARN, ERROR и неуспешных итогов;
- в Jaeger есть сервисы `batch-processing` и `import-client` и нет спанов `/ready` и `/actuator`, хотя проверка здоровья ходит на `/ready` каждые 2 с;
- все долгоживущие контейнеры работают и healthy (у Filebeat проверка по HTTP, у Jaeger — по `/status`), разовые `es-setup` и `kibana-setup` завершились с кодом 0;
- ни один контейнер не перезапускался и не был убит нехваткой памяти: `RestartCount`, код выхода, `OOMKilled` и время запуска сверяются со снимком до сценариев (`logs/state-before.txt`); исключён `loader` — его останавливает и поднимает сценарий 11.

Наблюдения в конце прогона (печать, не проверка):
- память по `docker stats`: Grafana 343 из 448 МиБ (77 %), Elasticsearch 1,24 из 1,5 ГиБ (83 %), Logstash 599 из 768 МиБ (78 %), PostgreSQL 186 из 256 МиБ (73 %), Jaeger 26 из 256 МиБ (10 %) — строки `docker stats` в [run-scenarios.log](batch-processing/run-scenarios.log);
- сервисы в Jaeger — `batch-processing`, `import-client` и `jaeger` (собственные трассы Jaeger во встроенной конфигурации); спаны `batch-processing` — `http post /imports`, `http post /pubsub/push`, `import-product-job`, `load-step`, `apply-step`;
- строк в Elasticsearch за прогон: сервис — 176 (146 в `batch-app`, 30 в `batch-errors`), клиент — 23 (15 и 8).

Ещё проверено:
- Тесты Gradle: 81 из 81 ([build.log](batch-processing/logs/build.log)). Образ сервиса собирается `./gradlew build` внутри Docker, тесты идут и там.
- `promtool check rules` и `promtool test rules`, `amtool check-config` — SUCCESS ([promtool-amtool.log](batch-processing/logs/promtool-amtool.log)). Правила тревог и их тесты перенесены из задания 5 без изменений: 14 кейсов, имена — в [batch-processing-test.yml](batch-processing/prometheus/tests/batch-processing-test.yml).
- Если Jaeger недоступен и сервису, загрузка идёт как обычно. Отправка спанов асинхронная, в логе сервиса появляется строка ERROR `HttpExporter` «Failed to export spans … timeout» — по одной на пачку спанов. Это проверено отдельным запуском `loader` без Jaeger, не в `run-scenarios.sh`.

## Скриншоты

Скриншоты стенда сняты в прогоне 14.12.2026: сценарии и проверки — 00:28–00:34 (лог кончается в 00:34:17), кадры Kibana, Grafana и Jaeger досняты сразу после прогона, в 00:34–00:39. Кадры терминала (11–15, 20) и 13 собраны из логов прогона: [build.log](batch-processing/logs/build.log), [promtool-amtool.log](batch-processing/logs/promtool-amtool.log), [run-scenarios.log](batch-processing/run-scenarios.log), [imports-curl-demo.txt](batch-processing/logs/imports-curl-demo.txt).

| № | Что видно |
|:-:|:-|
| [01](screenshots/01-kibana-trace-client-and-service.png) | Kibana Discover, сохранённый поиск «Трасса вызова», фильтр по `trace.id` сценария 1 (`e71bfa7f…`, та же трасса — в Jaeger на 18). 15 строк: клиент (`import-client`) и сервис (`batch-processing`), колонки `service.name`, `trace.id`, `span.id`, `url.path`, `http.request.method`, `log.level`, `message` |
| [02](screenshots/02-kibana-trace-spans.png) | Та же трасса, только сервис: `span.id` и логгер. Строки контроллера и запуска идут со спаном запроса, строки шагов — со спаном задания, применение отчёта — со спаном шага `applyStep` |
| [03](screenshots/03-kibana-trace-rejected-lines.png) | Сценарий 3: строки WARN об отклонённых строках с тем же `trace.id` в потоке `batch-errors`, спан шага `loadStep` |
| [04](screenshots/04-kibana-trace-data-error.png) | Сценарий 4 (`DATA_ERROR`): 16 строк одной трассы — те, что Logstash кладёт в `batch-errors` (фильтр в строке поиска повторяет правило раскладки: WARN, ERROR и неуспешные итоги). WARN об отклонённых строках, ERROR сервиса, строки уровня INFO «Загрузка FAILED» и «Итог по файлу», ERROR клиента |
| [05](screenshots/05-kibana-document-fields.png) | Одна строка сервиса целиком: `trace.id`, `span.id`, `url.path`, `http.request.method`, `log.logger`, контейнер |
| [06](screenshots/06-kibana-client-only-service-down.png) | Сценарий 11: сервис остановлен, в трассе только строки клиента, вторая — ERROR |
| [07](screenshots/07-kibana-all-traces-imports.png) | Итоговые строки клиента со статусом HTTP: у каждого вызова свой `trace.id`, код ответа и итог |
| [08](screenshots/08-grafana-red-rate.png) | Дашборд Grafana из задания 5, частота запросов по маршрутам за время прогона |
| [09](screenshots/09-grafana-red-errors.png) | Панель «Errors» задания 5 считает итоги, на которые push ответил бы не 2xx, по `import_outcomes_total`. Столбики — `FILE_NOT_FOUND` из сценария 5 (для Pub/Sub это 400) и `FUTURE_DATE` из сценария 6. `BAD_NAME` из сценариев 7 и 13 сюда не попадает: неверный `objectId` в `/imports` отклоняет контроллер до `ImportService`, и счётчик итогов не растёт. Красная область — тревога `ImportJobFailed`: задание упало в сценарии 4 |
| [10](screenshots/10-grafana-red-duration.png) | Время ответа: p95 и среднее по маршрутам |
| [11](screenshots/11-terminal-scenario1-client-and-service.png) | Сценарий 1 в терминале: строки клиента с `traceparent`, строки сервиса с тем же `trace.id` и та же трасса из API Jaeger — 5 спанов с родителями и длительностями |
| [12](screenshots/12-terminal-imports-curl.png) | `POST /imports` вручную через curl с `traceparent`: ответ с тем же `traceId` и строки сервиса этой трассы |
| [13](screenshots/13-terminal-tests-promtool.png) | Тесты Gradle (81, из [build.log](batch-processing/logs/build.log)) и проверки promtool и amtool |
| [14](screenshots/14-terminal-scenarios-summary.png) | Сводка `run-scenarios.sh`: заголовки сценариев и все проверки OK |
| [15](screenshots/15-terminal-service-down-and-es.png) | Сценарий 11 и итог прогона: Logstash, `spring.batch.job.active`, `secret`, память контейнеров, строки в Elasticsearch, сервисы и спаны в Jaeger |
| [16](screenshots/16-grafana-imports-errors.png) | Новая панель «Errors — ответы POST /imports с ошибкой»: столбики 4xx — сценарии 4–7 и 13, ряд 5xx — с нулём. Красная область — та же тревога `ImportJobFailed` после сценария 4 |
| [17](screenshots/17-jaeger-search-import-client.png) | Jaeger, поиск по сервису `import-client`: 10 трасс вызовов клиента, в каждой спаны двух сервисов, колонки с числом спанов, ошибками и длительностью. Трасса сценария 11 — только спан клиента, сценария 14 — 1,6 мин: клиент ушёл через 3 с, а сервис догружал файл |
| [18](screenshots/18-jaeger-trace-tree.png) | Jaeger, трасса сценария 1 по полному `trace.id` (`e71bfa7fcf9aebd8dc38c36ce05fabe0`, как в Kibana на 01). Дерево с длительностями: `import-client` 708 мс → `http post /imports` 624 мс → `import-product-job` 416 мс → `load-step` 181 мс и `apply-step` 163 мс. Это округление интерфейса Jaeger: дамп API `/api/v3/traces` даёт 415 и 180 мс у `import-product-job` и `load-step`, таблица в ADR-008 — из дампа |
| [19](screenshots/19-jaeger-client-span-attributes.png) | Тот же спан клиента раскрыт: атрибуты `http.request.method`, `http.response.status_code`, `url.full`, `import.object_id`, `import.outcome`, ресурс `service.name=import-client`, его `span.id` |
| [20](screenshots/20-terminal-jaeger-down-and-cli.png) | Сценарии 15 (Jaeger недоступен клиенту) и 16 (режим cli) в терминале |

## Что изменилось относительно задания 5

| Файл | Изменение |
|---|---|
| `build.gradle` | `micrometer-tracing-bridge-otel` и `opentelemetry-exporter-otlp` |
| `application.properties`, `application-cli.properties` | Режим по умолчанию — `service`, веб-приложение. Режим `cli` — только профилем `cli`. Переименование `traceId`/`spanId` в `trace.id`/`span.id`, выборка трасс 100 % |
| `ImportJobRunner` | включается только при `product-import.mode=cli`, без `matchIfMissing` |
| `BatchConfiguration` | как в задании 5: своего бина `BatchObservabilityBeanPostProcessor` нет, его регистрирует автонастройка actuator; фильтр метров убирает дубль `spring.batch.job.active` |
| `ImportOutcome` | второй статус ответа `apiStatus` — для `/imports` |
| `ImportService` | строка итога пишет оба статуса и поле `import.api_status` |
| `ObjectIds` | как в заданиях 4–5, теперь и для `/imports` |
| `ImportsController`, `RequestLogContextFilter` | новые; путь в `url.path` — без строки запроса и без параметров после «;». Контроллер при старте создаёт с нулём ряды ответов с ошибкой (`ImportMetrics.importsHttpTimer`) |
| `TracingConfiguration` | новый: спаны `/ready` и `/actuator` в Jaeger не отправляются |
| `docker-compose.yml` | проект `msa5-task6`, Jaeger v2, адрес приёма спанов у сервиса и клиента, клиент с меткой для Filebeat и ротацией логов, `SPRING_PROFILES_ACTIVE=cli` только у `app`, лимит Grafana 448 МиБ (в задании 5 то же значение) |
| `grafana/dashboards/batch-processing.json` | панель «Errors — ответы POST /imports с ошибкой» (4xx и 5xx) в ряду RED |
| `filebeat/filebeat.yml` | как в задании 5: HTTP для проверки здоровья, поиск файлов раз в секунду, дочитывание удалённых файлов |
| `elk-setup/` | в маппинге `import.api_status` и `url.full`, сохранённый поиск «Трасса вызова» |
| `data/wh-03/2026-12-05_1.csv` | отчёт с 12 ошибочными строками для сценария 4 |
| `run-scenarios.sh` | 16 сценариев задания 6 на полном стенде вместо сценариев задания 5, проверки трасс в Jaeger и состояния контейнеров в конце прогона |

## Ограничения

- Jaeger хранит трассы в памяти: после перезапуска контейнера они пропадают. Для облака — Cloud Trace по тому же OTLP или Jaeger с постоянным хранилищем (ADR-008, «Следующие шаги»).
- У push-запроса Pub/Sub своя трасса: контекст от отправителя файла не передаётся. Как его передать — ADR-008, «Следующие шаги».
- Память Grafana в конце прогона — 343 МиБ из 448 (77 %, `docker stats` в [run-scenarios.log](batch-processing/run-scenarios.log)): длинные окна и новые панели могут поднять её выше, запас небольшой.
- Стенд задания 6 — отдельный проект compose, но порты хоста те же, что в задании 5: два стенда одновременно не поднять.
