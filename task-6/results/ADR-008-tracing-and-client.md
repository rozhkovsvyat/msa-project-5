# ADR-008. Трейсинг запросов: id в логах, дерево трассы в Jaeger, клиент запуска загрузки

### **Название задачи:** запуск ETL-задачи по HTTP-запросу клиента, trace id, span id и URI в каждой строке лога вызова, трасса в Jaeger
### **Автор:** Святослав Рожков
### **Дата:** 08.12.2026
### **Статус:** принято

Сервис пакетной загрузки из заданий 4–5 получает эндпоинт `POST /imports`. Клиент передаёт путь файла, сервис синхронно выполняет задание Spring Batch и отвечает итогом. Режим `service` с этим эндпоинтом теперь режим по умолчанию: при старте сервис ничего не грузит.

Трейсинг — Micrometer Tracing с мостом OpenTelemetry. Клиент — скрипт bash с curl. Он сам начинает трассу: создаёт trace id и передаёт его в заголовке W3C `traceparent`. Сервис продолжает эту трассу. В каждой его строке лога о вызове есть `trace.id`, `span.id`, `url.path` и `http.request.method`.

Трасса видна в двух местах:
- **Логи** — JSON по Elastic Common Schema (ECS). Filebeat, Logstash и Elasticsearch из задания 5 везут их в Kibana. Там по одному `trace.id` находятся строки и клиента, и сервиса: запрос, задание и его шаги.
- **Jaeger v2**, как в уроке «Трейсинг». Сервис отправляет спаны по OTLP HTTP, клиент — свой спан по OTLP/HTTP JSON. В Jaeger трасса — одно дерево с длительностями: клиент → запрос сервиса → задание → шаги.

Код — в [batch-processing/](batch-processing/) и [client/](client/), прогоны и скриншоты — в [README](README.md). Архитектура сервиса — в [ADR-004](../../task-4/results/ADR-004-spring-batch-etl.md).

### **Что требуется**

Из условия задания 6 и урока «Трейсинг»:

| № | Требование | Как выполнено |
|:-:|:-|:-|
| Т1 | Задача запускается не при старте приложения, а вызовом эндпоинта | `POST /imports`, [ImportsController](batch-processing/src/main/java/com/example/batchprocessing/ImportsController.java). Режим `service` — режим по умолчанию (`product-import.mode=service`, веб-приложение): при старте ничего не грузится. Режим `cli` из задания 4 включается только профилем `cli` ([application-cli.properties](batch-processing/src/main/resources/application-cli.properties)). `ImportJobRunner` работает только при `product-import.mode=cli`, без `matchIfMissing`. В compose профиль `cli` задан только у сервиса `app`. Режим cli проверен в сценарии 16 |
| Т2 | Клиент на любом языке вызывает этот эндпоинт | [client/import-client.sh](client/import-client.sh): bash, curl и jq в образе Alpine, сервис `client` в compose |
| Т3 | Логи вызова с трейсингом: traceId, spanId, URI | Поля ECS `trace.id`, `span.id`, `url.path`, `http.request.method` в каждой строке запроса, в том числе в строках задания и шагов |
| Т4 | Выбрать, чем делать трейсинг, и обосновать | Разделы «Чем делать трейсинг», «Только логи или логи и Jaeger», «Какой Jaeger» |
| Т5 | Показать логи в ELK | Стек ELK задания 5, в compose задания 6 вместе с сервисом и клиентом. Скриншоты Kibana 01–07 — в README |
| Т6 | Урок: «В реализации трейсинга вы будете использовать Jaeger» — поиск и дерево трассы в Jaeger UI | Jaeger v2 в compose, спаны сервиса и клиента. Скриншоты Jaeger 17–19, тот же `trace.id` в Kibana — 01 |

### **Допущения**

| № | Допущение | Что будет, если оно неверно |
|:-:|:-|:-|
| Д1 | Для стенда хватит Jaeger с хранилищем в памяти: трассы живут до перезапуска контейнера | Постоянное хранилище Jaeger (Elasticsearch, Cassandra) или Cloud Trace в облаке — тот же OTLP, код не меняется (раздел «Следующие шаги») |
| Д2 | Отчёт смены — около 2 000 строк, загрузка идёт ~2 с (задание 4, сценарий 12). Синхронный ответ допустим | Для больших файлов нужен асинхронный запуск (вариант В в «API запуска») или Cloud Run jobs, как в ADR-004, Р10 |
| Д3 | Клиент — служебная программа: ERP, планировщик или человек. Он умеет ждать ответа до 5 минут | Если клиент ждать не может — асинхронный запуск |

## Решение

### Как идёт вызов

1. Клиент создаёт trace id (16 случайных байт, 32 символа hex) и id своего спана (8 байт, 16 символов). Id из одних нулей W3C запрещает, клиент такие отбрасывает. Заголовок — `traceparent: 00-<trace id>-<span id>-01`, флаг `01` значит «трасса записывается».
2. Клиент пишет строку лога со своими `trace.id` и `span.id` и вызывает `POST /imports` с телом `{"objectId": "wh-01/2026-11-30_1.csv"}`.
3. В сервисе фильтр наблюдения Spring (`ServerHttpObservationFilter`) читает `traceparent` и открывает спан запроса. Его родитель — спан клиента, trace id тот же. Micrometer Tracing кладёт id в MDC под ключами `traceId` и `spanId`.
4. [RequestLogContextFilter](batch-processing/src/main/java/com/example/batchprocessing/RequestLogContextFilter.java) кладёт в MDC `url.path` и `http.request.method`. Путь берётся из `UrlPathHelper.getPathWithinApplication`: без строки запроса и без параметров пути после «;» — в них могут быть данные клиента. После запроса ключи удаляются, иначе поток Tomcat унёс бы их в следующий запрос.
5. Контроллер проверяет `objectId` через [ObjectIds](batch-processing/src/main/java/com/example/batchprocessing/ObjectIds.java). Проверка та же, что у `/pubsub/push` и в `ImportService` для режима cli, как в заданиях 4–5. Неверный путь — ответ 400 `BAD_NAME`, задание не запускается.
6. Контроллер вызывает `ImportService`, тот — `JobLauncher`. Spring Boot запускает задание в том же потоке (`SyncTaskExecutor`), поэтому MDC запроса виден во всех строках задания.
7. Spring Batch открывает спаны задания и каждого шага. Реестр наблюдений ему передаёт `BatchObservabilityBeanPostProcessor`. Этот бин регистрирует автонастройка actuator `BatchObservationAutoConfiguration` с условием `@ConditionalOnMissingBean`. В строках шага `span.id` — спана шага.
8. Законченные спаны Spring Boot отправляет в Jaeger пачками раз в 5 с по OTLP HTTP. Запрос этого не ждёт. Адрес — свойство `management.otlp.tracing.endpoint`, в compose — переменная `MANAGEMENT_OTLP_TRACING_ENDPOINT=http://jaeger:4318/v1/traces`. Спаны `/ready` и `/actuator` не отправляются ([TracingConfiguration](batch-processing/src/main/java/com/example/batchprocessing/TracingConfiguration.java)).
9. Ответ — итог загрузки и тот же `traceId`. Клиент пишет вторую строку: статус HTTP, итог, длительность. Если сервис вернул другой trace id, клиент пишет WARN: заголовок потерялся по дороге.
10. Клиент отправляет свой спан в Jaeger (раздел «Клиент»). Его span id — тот же, что в `traceparent`, поэтому спан запроса сервиса встаёт под него.

Пример из прогона на полном стенде (сценарий 1, [run-scenarios.log](batch-processing/run-scenarios.log), скриншоты 01, 02 и 18):

| Кто | `span.id` | Строка лога | Спан в Jaeger |
|---|---|---|---|
| клиент | `8f392c563d9aa54c` | Запускаю загрузку файла wh-01/2026-11-30_1.csv … traceparent 00-3378bd7f…-8f392c563d9aa54c-01 | `POST /imports`, корень, 755 мс |
| сервис, спан запроса | `ee6c9879e1fd9cf3` | Запрос на загрузку файла wh-01/2026-11-30_1.csv; файл, склад, версия; запуск задания | `http post /imports`, 677 мс |
| сервис, спан задания | `2e7dd1047a9ed047` | Старт загрузки … Executing step: [loadStep] … [applyStep] | `import-product-job`, 456 мс |
| сервис, спан шага loadStep | `e28ba83601beadef` | при уровне INFO строк нет, см. ниже | `load-step`, 220 мс |
| сервис, спан шага applyStep | `161b9526811ffb8c` | Отчёт применён к остаткам … | `apply-step`, 46 мс |
| сервис, спан запроса | `ee6c9879e1fd9cf3` | Загрузка COMPLETED …; Итог по файлу … COMPLETED | — |
| клиент | `8f392c563d9aa54c` | Файл wh-01/2026-11-30_1.csv: HTTP 200, COMPLETED … 713 мс | — |

`trace.id` у всех строк и спанов — `3378bd7f9b243f8a5053f83ea6aa9a25`. Строк 15: 2 клиента и 13 сервиса, столько же нашла Kibana по этому `trace.id`. Спанов в Jaeger 5, у каждого родитель — строкой выше в таблице.

Спан клиента в Jaeger длиннее, чем время в его строке (755 и 713 мс): он кончается после записи итоговой строки.

У шага `loadStep` при уровне INFO строки со своим `span.id` есть, только когда есть отклонённые строки: в сценарии 3 у пяти строк WARN, в сценарии 4 у одиннадцати. Остальные строки шага пишутся после закрытия спана. В Jaeger спан шага виден всегда.

### Формат строк лога

Строка сервиса из прогона (`logging.structured.format.console=ecs`, без `process`):

```json
{"@timestamp":"2026-12-08T07:41:20.334139458Z","log":{"level":"INFO","logger":"com.example.batchprocessing.ImportsController"},
 "service":{"name":"batch-processing","version":"0.0.1-SNAPSHOT","environment":"poc-local","node":{}},
 "message":"Запрос на загрузку файла wh-01/2026-11-30_1.csv",
 "trace.id":"3378bd7f9b243f8a5053f83ea6aa9a25","span.id":"ee6c9879e1fd9cf3",
 "url":{"path":"/imports"},"http":{"request":{"method":"POST"}},"ecs":{"version":"8.11"}}
```

- Spring Boot выводит MDC как есть, то есть `traceId` и `spanId`. В ECS эти поля называются `trace.id` и `span.id`, поэтому они переименованы свойствами `logging.structured.json.rename.*` (есть с Spring Boot 3.5). Это проверяет тест [ImportsTracingLogTest](batch-processing/src/test/java/com/example/batchprocessing/ImportsTracingLogTest.java).
- `trace.id` выходит одним ключом с точкой, `url.path` — вложенным объектом. Elasticsearch понимает оба вида одинаково: имя с точкой он разворачивает в объект. В Kibana оба поля ищутся одинаково (скриншот 05).
- Клиент пишет те же поля (`service.name: import-client`) плюс:
  - `url.full`;
  - `http.response.status_code`;
  - `event.duration` в наносекундах;
  - `labels.object_id`, `labels.outcome`.
- В шаблоне индекса задания 5 динамический маппинг выключен. Поля `trace.id`, `span.id`, `url.path`, `http.request.method` (`keyword`) и `http.response.status_code` (`long`) там уже были. Для задания 6 добавлены `url.full` (`keyword`) и `import.api_status` (`integer`).

### Статусы ответа

У push-подписки Pub/Sub и у клиента разный смысл статусов. Для Pub/Sub 200 — «не доставлять снова», даже если файл не загружен: ошибку данных повтор не исправит. Клиенту `/imports` статус должен сказать, загружен ли файл.

Поэтому у `ImportOutcome` два статуса: `httpStatus` для Pub/Sub и `apiStatus` для `/imports`. Строка итога пишет оба, а `import.api_status` попадает в Elasticsearch отдельным полем.

| Итог | Pub/Sub | `/imports` | Код выхода клиента |
|---|:-:|:-:|:-:|
| `COMPLETED`, `ALREADY_LOADED` | 200 | 200 | 0 |
| `DATA_ERROR` — ошибок больше лимита | 200 | 422 | 1 |
| `FILE_NOT_FOUND` | 200 | 404 | 1 |
| `BAD_NAME` — `objectId` не по правилам: пустой, длиннее 512 символов, недопустимые символы (`%2e%2e`, `\`), сегмент `..`, абсолютный путь, реальный путь за пределами бакета | 400 | 400 | 1 |
| `FUTURE_DATE` | 400 | 422 | 1 |
| `IN_PROGRESS` | 409 | 409 | 1 |
| `INFRA_ERROR`, `LAUNCH_CONFLICT`, `SHUTTING_DOWN`, `STOPPED` | 503 | 503 | 1 |
| сервис недоступен | — | — | 2 |
| нет ответа за `TIMEOUT_SECONDS` (300 с) | — | — | 3 |
| в образе нет `curl`, `jq` или `od` | — | — | 4 |

Статусы всех итогов сверяет с этой таблицей параметризованный тест [ImportOutcomeTest](batch-processing/src/test/java/com/example/batchprocessing/ImportOutcomeTest.java). Итог без строки в таблице тест не пропустит.

На стенде проверены 200, 422 (`DATA_ERROR` и `FUTURE_DATE`), 404, 400 и коды клиента 0, 1, 2 и 3 (сценарии 1–7, 11, 13–15). 409, 503 и код 4 есть только в коде.

На дашборде Grafana ответы `/imports` с ошибкой показывает панель «Errors — ответы POST /imports с ошибкой» (решение владельца 08.12.2026). Ряд 4xx — «отказ по запросу или данным»: бизнес-исход, а не ошибка сервиса. Ряд 5xx — «сбой сервиса». Ряды 400, 404, 409, 422 и 503 создаются при старте с нулём (`ImportMetrics.importsHttpTimer`). Иначе ряд со статусом появлялся бы с первым ответом сразу с единицей, и `rate()` этот ответ не увидел бы. Тест [ImportsHttpMetersTest](batch-processing/src/test/java/com/example/batchprocessing/ImportsHttpMetersTest.java) проверяет, что настоящий ответ Spring MVC с тем же статусом попадает в этот же ряд.

## Чем делать трейсинг

Решение владельца (07.12.2026): OpenTelemetry через мост Micrometer Tracing.

**А. Micrometer Tracing и мост OpenTelemetry** (`micrometer-tracing-bridge-otel`) — выбран
- **Плюсы:** Родной для Spring Boot 3: зависимости actuator, мост и экспортёр OTLP, свойства выборки и адреса. Входящий `traceparent` подхватывается сам, id попадают в MDC. Spring Batch 5 через Observation API даёт спаны задания и шагов. OpenTelemetry — открытый стандарт CNCF, формат заголовка — W3C Trace Context. Экспорт по OTLP принимают Jaeger (проверено на стенде), Grafana Tempo, Elastic APM и Google Cloud Trace (по документации, не проверялось)
- **Минусы:** Нужен actuator — в задании 5 он уже есть ради метрик. Ключи MDC не по ECS — переименованы свойством. Выборка по умолчанию 10 %. На id в логе она не влияет: они есть и при доле 0 ([UnsampledTraceLogTest](batch-processing/src/test/java/com/example/batchprocessing/UnsampledTraceLogTest.java)). Доля решает, записывать ли спан и отправлять ли его в Jaeger; на стенде 100 %

**Б. Micrometer Tracing и мост Brave (`micrometer-tracing-bridge-brave`), как в шаблоне `task-5/initial`**
- **Плюсы:** Тот же Micrometer, код такой же. Brave — зрелая библиотека Zipkin
- **Минусы:** Экосистема Zipkin, экспорт — в Zipkin-совместимые системы. Отрасль идёт к OpenTelemetry: с ним одна библиотека для трасс, метрик и логов

**В. OpenTelemetry Java agent (`-javaagent`, v2.x)**
- **Плюсы:** Код не меняется: агент сам инструментирует Tomcat, JDBC и кладёт id в MDC
- **Минусы:** Spring Batch 5 агент не поддерживает (в списке библиотек — «3.0+, кроме 5.0+»), спанов задания и шагов не будет. Ключи MDC — `trace_id` и `span_id`. Вместе с Micrometer — две системы инструментирования

**Г. Свой заголовок `X-Request-Id` и фильтр, который кладёт его в MDC**
- **Плюсы:** Ни одной зависимости, понятно с первого взгляда
- **Минусы:** Велосипед: нет стандарта заголовка, нет спанов — нельзя отличить шаг задания от запроса. С Jaeger, Cloud Trace и балансировщиками не совместим. Все места передачи id надо писать руками

**Д. Spring Cloud Sleuth**
- **Плюсы:** Был стандартом в Spring Boot 2
- **Минусы:** С Spring Boot 3 не работает: его заменил Micrometer Tracing. Отклонён

**Почему OpenTelemetry, а не Brave.** Для логов оба моста дают одно и то же: id в MDC, `traceparent` на входе. Разница — в том, куда трассы идут дальше. OpenTelemetry — общий стандарт, его протокол OTLP принимают и Jaeger, и облака, в том числе GCP, где живёт сервис по ADR-004. Код от выбора не зависит: приложение работает с фасадом Micrometer, мост меняется зависимостью. Агент (вариант В) отпал, потому что не видит Spring Batch 5. Свой заголовок (Г) не даёт ни спанов, ни стандарта.

## Только логи или логи и Jaeger

Решение (08.12.2026): логи в ELK и Jaeger для дерева трассы. Владелец поручил привести задание к уроку «Трейсинг», где трассы показывает Jaeger.

**А. Только логи в ELK: `trace.id` и `span.id` в каждой строке, поиск в Kibana**
- **Плюсы:** Ничего лишнего на стенде. Условие задания («traceId, spanId, URI в логах», «показать логи в ELK») выполнено
- **Минусы:** Не видно, где ушло время: длительность шага приходится вычитать из времени строк. Урок строит трейсинг на Jaeger

**Б. Логи в ELK и Jaeger для дерева трассы** — выбран
- **Плюсы:** Так делает урок «Трейсинг». Дерево показывает длительность каждого спана и где ушло время: в сценарии 14 видно, что клиент ушёл через 3 с, а запрос сервиса шёл 1,6 мин. OTLP — стандарт: в облаке тот же экспорт идёт в Cloud Trace, меняется только адрес. Логи остаются: что именно писал сервис, видно в Kibana
- **Минусы:** Ещё один контейнер (на стенде 18–29 МиБ из 256). Хранилище в памяти: после перезапуска трассы пропадают

## Какой Jaeger

Решение: Jaeger v2, образ `jaegertracing/jaeger:2.23.0`, встроенная конфигурация all-in-one с хранилищем в памяти, приём по OTLP.

**А. Jaeger v2** (`jaegertracing/jaeger:2.23.0`), приём OTLP — выбран
- **Плюсы:** Последний выпуск (2.23.0 от 05.11.2026, GitHub releases; `docker manifest inspect` — образы linux/amd64 и arm64). Без `--config` запускает all-in-one с хранилищем в памяти, как образ урока. Порт 4318 `/v1/traces` принимает OTLP protobuf и OTLP JSON: так шлют и Spring Boot, и клиент на curl. Проверка здоровья — `:13133/status`
- **Минусы:** API запросов только `/api/v3/...` (OTLP JSON). Старый `/api/traces` в 2.23 отвечает 404 (проверено), поэтому сценарии ходят в v3. В списке сервисов есть `jaeger` — собственные трассы Jaeger во встроенной конфигурации

**Б. `jaegertracing/all-in-one` (v1), как в уроке**
- **Плюсы:** Образ из урока, тот же UI
- **Минусы:** Последний образ — 1.76.0 от 03.12.2025 (Docker Hub). С января 2026 выходят только версии v2: последний общий выпуск — «v1.76.0 / v2.13.0» от 03.12.2025, дальше v2.14.0 и новее. v2 вышел в ноябре 2024 («v1.63.0 / v2.0.0» от 10.11.2024), документация Jaeger ведёт на миграцию с v1

**В. Экспортёр jaeger.thrift из урока (`opentelemetry-exporter-jaeger`, порт 6831/udp)**
- **Плюсы:** Пример урока
- **Минусы:** Пакет Python не развивается: последняя версия 1.21.0 от 07.11.2023, в описании — «Since v1.35, the Jaeger supports OTLP natively. Please use the OTLP exporter instead» и «no longer being tested» (PyPI). OTel Collector убрал экспортёры в формат Jaeger с v0.85.0 и рекомендует OTLP (блог OpenTelemetry, 2023). В OpenTelemetry Java, на котором работает мост Micrometer, экспортёр Jaeger последний раз вышел в версии 1.34.1 от 11.01.2024 (Maven Central). Spring Boot 3.5 настраивает экспорт OTLP и Zipkin, а Jaeger — нет. В Jaeger 2.23 порты 6831/6832 UDP ещё работают: статус «Stable, Deprecated», удаление не запланировано (документация Jaeger 2.23, «APIs»)

**Порты.** Наружу — только UI и API на `127.0.0.1:16686`. Приём спанов (4317, 4318) доступен внутри сети compose: сервис и клиент работают там же. `mem_limit` — 256 МиБ, в прогоне занято 18 МиБ после сценариев и 29 МиБ после скриншотов.

**Свойства Spring Boot 3.5** сверены с метаданными `spring-boot-actuator-autoconfigure-3.5.3.jar`:
- `management.otlp.tracing.endpoint` — «URL to the OTel collector's HTTP API», без значения по умолчанию. Без адреса экспортёр не создаётся: в тестах и при запуске без Jaeger спаны никуда не уходят;
- `management.otlp.tracing.transport` — по умолчанию `http`;
- `management.tracing.opentelemetry.export.schedule-delay` — по умолчанию 5 с;
- `management.tracing.sampling.probability` — по умолчанию 0.1, у нас 1.0.

Вид `management.opentelemetry.tracing.export.otlp.*` и стартер `spring-boot-starter-opentelemetry` — из Spring Boot 4, в 3.5 их нет. То, что спаны доходят, проверено дважды. Тест [OtlpExportTest](batch-processing/src/test/java/com/example/batchprocessing/OtlpExportTest.java) поднимает HTTP-сервер на `/v1/traces` и ловит спан `POST /imports` с trace id клиента и его span id в роли родителя. На стенде трасса сценария 1 есть в Jaeger.

## API запуска

**А. Оставить `POST /pubsub/push` с конвертом Pub/Sub**
- **Плюсы:** Кода нет
- **Минусы:** Клиенту надо собирать конверт Pub/Sub. URI говорит о Pub/Sub, а не о запуске. Статусы — для Pub/Sub: ошибка данных отвечает 200

**Б. Синхронный `POST /imports`** с телом `{"objectId": "..."}`, в ответе итог — выбран
- **Плюсы:** Тот же `ImportService`, ~30 мин работы. Запрос и задание в одном потоке, поэтому trace id сам попадает в логи задания. Клиент сразу знает итог
- **Минусы:** Долгая загрузка держит соединение. Для 2 000 строк это ~2 с — допустимо

**В. Асинхронный: ответ 202 и `GET /imports/{id}`**
- **Плюсы:** Правильно для долгих задач, соединение не держится
- **Минусы:** +1,5 ч. Контекст трассы надо явно переносить в пул потоков (Micrometer Context Propagation). Клиенту нужен цикл опроса

`/pubsub/push` остался: им пользуется push-подписка Pub/Sub из ADR-004. Сейчас Pub/Sub не приносит контекст трассы отправителя, поэтому у push-запроса трасса начинается в сервисе (сценарий 9). Как передать контекст — в «Следующих шагах».

## Клиент

**А. bash и curl в контейнере** — выбран
- **Плюсы:** ~30 мин. Наставник в чате курса ответил, что curl хватит. Заголовок `traceparent` и спан для Jaeger видны прямо в коде. Образ — Alpine с bash, curl, jq и coreutils
- **Минусы:** Спан собирается руками в JSON, а не библиотекой. Один спан на вызов, без вложенных

**Б. Python: requests с ручным `traceparent` или OpenTelemetry SDK**
- **Плюсы:** SDK сам соберёт и отправит спан, как в примере урока
- **Минусы:** Ещё один язык и образ. С SDK — ещё и настройка экспорта

**В. Java: Spring Boot, `CommandLineRunner` и `RestClient` из builder**
- **Плюсы:** Контекст и спан передаются сами, логи в ECS, как у сервиса
- **Минусы:** 1–1,5 ч, ещё один Gradle-проект ради одного запроса

Клиент — сервис `client` в compose с профилем `client` и меткой `co.elastic.logs/enabled: "true"`, по которой Filebeat берёт его лог.

- Запуск — `docker compose --profile client run client <objectId>`, без `--rm`. `run-scenarios.sh` удаляет контейнеры клиента в конце прогона.
- С `--rm` строки тоже доходят до Elasticsearch: Filebeat ищет новые файлы раз в секунду и дочитывает удалённые. Это проверено в задании 5.
- Лог контейнера клиента ротируется: файлы по 1 МБ, не больше двух.
- `COPY --chmod` в [Dockerfile](client/Dockerfile) требует BuildKit. В Docker 23+ и Docker Desktop он включён по умолчанию, со старым сборщиком — `COPY` без флага и `RUN chmod 755`.
- Перед вызовом скрипт проверяет, что есть `curl`, `jq` и `od`, иначе выходит с кодом 4.

**Спан клиента.** После вызова клиент отправляет `POST $OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` (в compose — `http://jaeger:4318/v1/traces`, `Content-Type: application/json`). Формат — OTLP/HTTP JSON по спецификации OTLP:
- `resource`: `service.name=import-client`;
- `name`: `POST /imports`, `kind`: 3 (CLIENT);
- `traceId` и `spanId` — hex-строки, те же, что в `traceparent`;
- `startTimeUnixNano` и `endTimeUnixNano` — наносекунды Unix (`date +%s%N`) десятичными строками: 64-битные поля в OTLP JSON кодируются строками, приёмник допускает и числа;
- атрибуты: `http.request.method`, `url.full`, `http.response.status_code`, когда ответ был, плюс `import.object_id` и `import.outcome`;
- `status`: `{"code": 2, "message": …}` (ERROR), если ответ не 2xx, сервис недоступен или не ответил вовремя; иначе статус не задан.

Отправка best-effort: curl с тайм-аутом 5 с. Если Jaeger недоступен или ответил не 2xx, клиент пишет WARN «Спан клиента не отправлен в Jaeger», а код выхода не меняется (сценарий 15). Пустой `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` — не отправлять.

## Объединение с заданием 5

Задание 6 добавляет трейсинг, Jaeger и клиент к коду и стенду задания 5. Что решено при объединении:

**Режим по умолчанию**
- **Решение:** `service`: веб-приложение, задание запускают `/imports` и `/pubsub/push`. Режим `cli` — только профилем `cli`
- **Почему:** Т1: задача запускается вызовом эндпоинта, а не при старте. Без профиля сервис не начнёт загрузку сам

**`BatchObservabilityBeanPostProcessor`**
- **Решение:** Как в задании 5 после ревью: своего бина нет, остался бин автонастройки actuator
- **Почему:** Автонастройка `BatchObservationAutoConfiguration` регистрирует его сама (`@ConditionalOnMissingBean`, класс в `spring-boot-actuator-autoconfigure-3.5.3`). Проверено прогоном: есть спаны задания и шагов в логах и в Jaeger, таймер `spring_batch_job_seconds_count` считает задания (COMPLETED — 4, FAILED — 1, сценарий 10)

**`ObjectIds` и `ImportService.insideBucket`**
- **Решение:** Как в заданиях 4–5 после ревью, без изменений, вместе с тестами `ObjectIdsTest` и `ImportServicePathTest`. Проверка — и в `/imports`
- **Почему:** Одна проверка `objectId` для всех входов: `/imports`, `/pubsub/push`, `--inputFile` в режиме cli

**`build.gradle`**
- **Решение:** Зависимости задания 5 (actuator, `micrometer-registry-prometheus`, он же в тестах), мост OpenTelemetry и экспортёр OTLP задания 6 вместе
- **Почему:** Actuator нужен обоим заданиям

**`application.properties`**
- **Решение:** Метрики задания 5 и трейсинг задания 6 в одном файле. Адреса Jaeger в файле нет, его даёт окружение
- **Почему:** Пароля БД в файле нет, как и в задании 5: он приходит только через `SPRING_DATASOURCE_PASSWORD` из `.env`. Без адреса Jaeger тесты и запуск без стенда не пытаются отправлять спаны

**`ImportService`**
- **Решение:** Строка итога задания 5 (метрики итога) плюс статус `/imports` и поле `import.api_status`
- **Почему:** Задание 5 считает итоги, задание 6 отдаёт клиенту свой статус

**Дашборд Grafana**
- **Решение:** Ряд RED: четыре панели вместо трёх, новая — «Errors — ответы POST /imports с ошибкой». Панель ошибок push осталась
- **Почему:** Решение владельца 08.12.2026: ответы `/imports` с ошибкой раньше не было видно на дашборде

**Лимит памяти Grafana**
- **Решение:** 448 МиБ вместо 384, в задании 5 тоже (отдельный коммит там)
- **Почему:** Решение владельца 08.12.2026: при 384 МиБ было занято 82–89 %

**Маппинг и объекты Kibana**
- **Решение:** Добавлены `url.full`, `import.api_status` и сохранённый поиск «Трасса вызова: клиент и сервис (задание 6)»
- **Почему:** Поля клиента и колонки для поиска по трассе

**`docker-compose.yml`**
- **Решение:** Проект `msa5-task6`, сервисы `jaeger` и `client`. Лимиты памяти и проверка здоровья Filebeat — как в задании 5
- **Почему:** Отдельный проект со своими контейнерами и томами, стенд задания 5 не меняется. Порты только на 127.0.0.1

**Исправления задания 5 по ревью**
- **Решение:** Перенесены в код задания 6 (список ниже)
- **Почему:** В `ImportService` перехват `RuntimeException` ведёт к `INFRA_ERROR`, а это ответ 503 и для Pub/Sub, и для `/imports`

Перенесённые исправления задания 5:
- защита тревоги `ImportJobSlow` от маленьких файлов и её тесты;
- ряды таймеров шагов с нулём;
- итоги неуспешных загрузок в `batch-errors`;
- границы гистограмм, панели дашборда;
- общий перехват `RuntimeException` в `ImportService`;
- фильтр дубля `spring.batch.job.active`;
- Filebeat: проверка здоровья по HTTP `localhost:5066`, поиск файлов раз в секунду, дочитывание удалённых файлов.

## Риски

| № | Риск | Что сделано или что делать |
|:-:|:-|:-|
| Р1 | Большой файл: синхронный запрос держит соединение и упирается в тайм-аут клиента или Cloud Run | Тайм-аут клиента — 300 с (`TIMEOUT_SECONDS`). Если ответа нет, клиент выходит с кодом 3 и пишет ERROR «Нет ответа за N с, загрузка могла продолжиться — проверить по trace.id …». Задание идёт в потоке запроса и не прерывается, когда клиент перестал ждать. Проверено в сценарии 14: файл на 400 000 строк, клиент ждал 3 с, итог `COMPLETED` с тем же `trace.id` пришёл через 93 с, в Jaeger трасса длится 1,6 мин. Если сервис оборвёт запрос сам, повтор продолжит загрузку с последнего коммита (ADR-004). Для больших файлов — вариант В или Cloud Run jobs |
| Р2 | Выборка 100 % дорога при большом потоке вызовов | На стенде вызовов единицы, Jaeger хранит их в памяти. В облаке долю снизить, id в логах останутся. При доле 0 у невыбранного запроса `trace.id` и `span.id` в строке есть. Запрос с флагом `01` в `traceparent` выбирается при любой доле, потому что выборка следует решению родителя. Оба случая проверяет [UnsampledTraceLogTest](batch-processing/src/test/java/com/example/batchprocessing/UnsampledTraceLogTest.java) |
| Р3 | Клиент может прислать любой trace id | Trace id — не средство защиты, им только связывают записи. Права на запуск — как у `/pubsub/push` в облаке: вызов только с OIDC-токеном сервисного аккаунта (ADR-004) |
| Р4 | Строки слушателя `afterJob` («Загрузка COMPLETED») идут со спаном запроса, а не задания | Так закрывает спан Spring Batch 5.2, это видно на прогоне (скриншот 01). Trace id у строки тот же, поиск по трассе её находит. В режиме cli спана запроса нет, и эти строки идут без id (сценарий 16) |
| Р5 | Строки трассы теряются по дороге в Elasticsearch | Проверено на стенде: в сценариях 1–8, 11–13, 15 и 16 строк трассы в Elasticsearch столько же, сколько в выводе контейнеров. За прогон: сервис — 177 строк (146 в `batch-app`, 31 в `batch-errors`), клиент — 23 (15 и 8) |
| Р6 | В трассе первого вызова после старта была строка WARN «The meter (spring.batch.job.active) registration has failed» | Это метрики, а не трейсинг. Spring Batch 5.2 сам создаёт таймер `spring.batch.job.active` с тегом `spring.batch.job.active.name`, а обработчик наблюдений Micrometer — второй с тем же именем и другими тегами. Реестр Prometheus второй отвергает. Исправлено, как в задании 5: фильтр метров в `BatchConfiguration` убирает дубль. Тест [SpringBatchPrometheusMetersTest](batch-processing/src/test/java/com/example/batchprocessing/SpringBatchPrometheusMetersTest.java) на реестре Prometheus: без фильтра одна ошибка регистрации, с фильтром — ни одной. На стенде таких строк в логе сервиса за прогон — 0 |
| Р7 | Данные клиента в логе: строка запроса и параметры пути после «;» (например, токен) | Исправлено. `url.path` — без строки запроса и без параметров пути (`UrlPathHelper.getPathWithinApplication`). Тесты: `ImportsTracingLogTest` (настоящий `POST /imports;token=secret`) и `RequestLogContextFilterTest`. На стенде — сценарии 8 и 12: слова `secret` нет ни в выводе сервиса, ни в Elasticsearch, в том числе по `url.path:*secret*`. Полный URI пишут только строки DEBUG Spring MVC. Сервис работает на INFO, а Logstash отбрасывает DEBUG и TRACE |
| Р8 | Выход за пределы бакета через `objectId`: `..`, `%2e%2e`, `\`, абсолютный путь, символическая ссылка | Исправлено, как в заданиях 4–5 после ревью. [ObjectIds](batch-processing/src/main/java/com/example/batchprocessing/ObjectIds.java) пропускает только латинские буквы, цифры, «.», «_», «-» и «/», не длиннее 512 символов. Реальный путь (`toRealPath` ближайшей существующей части, ссылки раскрываются) должен остаться внутри каталога бакета. Проверка — в `/imports`, `/pubsub/push` и в `ImportService`, иначе `BAD_NAME`. Тесты `ObjectIdsTest` (17 случаев, в том числе ссылка) и `ImportServicePathTest`, на стенде — сценарии 7 и 13 |
| Р9 | Jaeger недоступен | Загрузка от него не зависит. Клиент пишет WARN, код выхода прежний (сценарий 15). Сервис отправляет спаны асинхронно и пишет одну строку ERROR `HttpExporter` «Failed to export spans … timeout» на пачку. По правилам Logstash строка ERROR уходит в `batch-errors`. Проверено отдельным запуском `loader` без Jaeger, без ELK |
| Р10 | Jaeger в памяти: трассы пропадают при перезапуске, объём ограничен лимитом контейнера | Допущение стенда (Д1). Лимит 256 МиБ, занято до 29 МиБ. Для облака — Cloud Trace или Jaeger с постоянным хранилищем |
| Р11 | Служебные запросы заслоняют вызовы в Jaeger: проверка здоровья ходит на `/ready` каждые 2 с, Prometheus — на `/actuator/prometheus` раз в 15 с | `SpanExportingPredicate` в [TracingConfiguration](batch-processing/src/main/java/com/example/batchprocessing/TracingConfiguration.java) не отправляет их спаны. Наблюдение остаётся, поэтому метрики `http_server_requests` и id в логе прежние. Проверено: `OtlpExportTest` (спана `/actuator/health` в отправленном нет), на стенде спанов `/ready` и `/actuator` в Jaeger нет |

## Следующие шаги (вне задания)

- **Pub/Sub и контекст трассы.** Отправитель кладёт `traceparent` в атрибуты сообщения Pub/Sub. `PushController` читает его из `message.attributes` и открывает спан запроса его потомком. Сейчас у `/pubsub/push` своя трасса, начатая в сервисе (сценарий 9). Так загрузка файла пользователем и его обработка окажутся в одной трассе.
- **Облако.** Тот же экспорт OTLP — в Cloud Trace: меняется адрес `management.otlp.tracing.endpoint` (или коллектор OpenTelemetry рядом с сервисом), код не меняется. Долю выборки снизить (Р2).
- В Cloud Logging связь строки с трассой даёт поле `logging.googleapis.com/trace` в JSON-строке лога. Добавить его, если логи пойдут туда, а не в ELK (по документации GCP, не проверялось).

## Проверка

- Тесты Gradle: 79 из 79 ([build.log](batch-processing/logs/build.log)). Тесты задания 6:
  - [ImportsTracingLogTest](batch-processing/src/test/java/com/example/batchprocessing/ImportsTracingLogTest.java) — Tomcat и мост OpenTelemetry настоящие. Проверяет, что строка лога содержит trace id из `traceparent`, свой span id, `url.path` и `http.request.method`. Ещё проверяет статусы `/imports`, отказ `BAD_NAME` для `%2e%2e/%2e%2e/tmp/…`, `wh-01/../x`, `/abs`, `a\b` и `url.path=/imports` при `POST /imports;token=secret`.
  - [OtlpExportTest](batch-processing/src/test/java/com/example/batchprocessing/OtlpExportTest.java) — спаны уходят по OTLP HTTP: спан `POST /imports` с trace id клиента и его span id в роли родителя, `service.name`, без спанов `/actuator`.
  - [UnsampledTraceLogTest](batch-processing/src/test/java/com/example/batchprocessing/UnsampledTraceLogTest.java) — id в логе при доле выборки 0.
  - [RequestLogContextFilterTest](batch-processing/src/test/java/com/example/batchprocessing/RequestLogContextFilterTest.java) — ключи MDC удаляются и после ошибки, параметров после «;» в `url.path` нет.
  - [ImportsHttpMetersTest](batch-processing/src/test/java/com/example/batchprocessing/ImportsHttpMetersTest.java) — ряды ответов `/imports` с ошибкой есть с нулём и считают настоящие ответы.
  - [ImportOutcomeTest](batch-processing/src/test/java/com/example/batchprocessing/ImportOutcomeTest.java) — таблица «Статусы ответа».
  - [ObjectIdsTest](batch-processing/src/test/java/com/example/batchprocessing/ObjectIdsTest.java), [ImportServicePathTest](batch-processing/src/test/java/com/example/batchprocessing/ImportServicePathTest.java) — проверка `objectId`.
- `promtool check rules`, `promtool test rules` (13 случаев), `amtool check-config` — SUCCESS: правила и тревоги задания 5 не сломаны.
- Полный стенд (сервис, PostgreSQL, Jaeger, Prometheus с агентом, Alertmanager, Mailpit, Grafana, Filebeat, Logstash, Elasticsearch, Kibana и клиент) — [run-scenarios.sh](batch-processing/run-scenarios.sh), 16 сценариев, проверок не прошло — 0.
  - Трасса сценария 1 в Jaeger: 5 спанов, корень — `import-client`, дерево клиент → запрос → задание → шаги.
  - Режим cli (сценарий 16): код выхода 0, строки задания с `trace.id` и `span.id`, трасса задания в Jaeger.
  - В конце прогона `logstash --config.test_and_exit` — Configuration OK.
  - Вывод — [run-scenarios.log](batch-processing/run-scenarios.log), строки и спаны каждого сценария — [batch-processing/logs/](batch-processing/logs/).
- Скриншоты Kibana, Grafana, Jaeger и терминала — в [README](README.md#скриншоты).
