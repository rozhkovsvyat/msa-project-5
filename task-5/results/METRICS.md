# Метрики и данные логов сервиса пакетной загрузки: что собираем и почему

Как метрики попадают в Prometheus — [ADR-005](ADR-005-metrics.md). Тревоги — [ADR-006](ADR-006-alerting.md). Логи — [ADR-007](ADR-007-logging.md). Дашборд — [grafana/dashboards/batch-processing.json](batch-processing/grafana/dashboards/batch-processing.json).

## С чего начинали

Сервис из [задания 4](../../task-4/results/README.md) загружает CSV-отчёты складов об остатках в таблицу `products`. Что важно бизнесу ([ADR-004](../../task-4/results/ADR-004-spring-batch-etl.md)):
- отчёт применён к остаткам. Если нет — остатки неверны, пока склад не пришлёт исправленный файл;
- отчёт на 2 000 строк обрабатывается в среднем до 30 с (Н1);
- в пиковый час 100–150 загрузок, на экземпляр — до 20 одновременно.

Отсюда три вопроса, на которые должны отвечать метрики:
1. Грузятся ли отчёты и с каким итогом? — бизнес-метрики.
2. Справляется ли сервис с потоком запросов? — RED по HTTP.
3. Хватает ли ему ресурсов? — USE по CPU, памяти, соединениям с БД и потокам.

И отдельно — жив ли сервис вообще (`up`).

## Бизнес-метрики: загрузки отчётов

Под именем метрики — тип, метки и откуда она: «свой» — счётчик сервиса в [ImportMetrics](batch-processing/src/main/java/com/example/batchprocessing/ImportMetrics.java), «Spring Batch» — стандартная метрика фреймворка.

| Метрика | Зачем |
|---|---|
| `import_outcomes_total`<br>счётчик, метка `outcome` (11 значений), свой | Главная метрика: сколько файлов чем закончилось. Видны и исходы, которые возникают до запуска задания (`BAD_NAME`, `FUTURE_DATE`, `FILE_NOT_FOUND`), — у Spring Batch их нет. По ней тревога `ImportJobFailed` |
| `spring_batch_job_seconds`<br>гистограмма, границы 5, 10, 30, 60, 120, 300, 600 с, метки `spring_batch_job_name` и `spring_batch_job_status`, Spring Batch | Длительность задания: p95 на дашборде. Граница 30 с — Н1, по ней видна доля заданий дольше 30 с (`le="30"`) |
| `import_rows_read_total`<br>счётчик без меток, свой | Строки, прочитанные успешными загрузками. Вместе с суммой длительности даёт среднее время на 2 000 строк — это и есть Н1. По нему тревога `ImportJobSlow` |
| `import_rows_applied_total`<br>счётчик без меток, свой | Сколько строк изменили остатки. Строки, где в остатках отчёт новее, прочитаны, но не применены |
| `import_rejected_lines_total`<br>счётчик без меток, свой | Отклонённые строки: ошибка формата или проверки. Рост — склад шлёт кривые файлы |
| `import_last_success_timestamp_seconds`<br>gauge, метка `warehouse`, свой | Когда у склада последний раз применился отчёт. Склад молчит сутки — повод позвонить. Значение живёт в памяти процесса, поэтому в запросе `max_over_time` за 7 дней: склад не пропадает после рестарта |
| `spring_batch_job_active_seconds_count`<br>gauge (long task timer), метка `spring_batch_job_active_name`, Spring Batch | Сколько заданий идёт сейчас (сумма по экземплярам). Близко к 20 на экземпляр — предел |
| `spring_batch_step_seconds`<br>таймер, метки `spring_batch_step_name` и `spring_batch_step_status`, Spring Batch | Время шагов `loadStep` и `applyStep`. Показывает, где задержка, когда сработала `ImportJobSlow` |

Примеры запросов PromQL, в том же порядке:

```promql
# исходы за сутки
sum by (outcome) (increase(import_outcomes_total[24h]))

# p95 длительности успешного задания
histogram_quantile(0.95, sum by (le) (rate(spring_batch_job_seconds_bucket{spring_batch_job_name="importProductJob", spring_batch_job_status="COMPLETED"}[15m])))

# среднее время на 2 000 строк (Н1) — только при ≥ 2 000 строк за 15 мин (ADR-006)
(
  2000 * sum(increase(spring_batch_job_seconds_sum{spring_batch_job_status="COMPLETED"}[15m]))
    / sum(increase(import_rows_read_total[15m]))
)
and on () sum(increase(import_rows_read_total[15m])) >= 2000

# применено строк в минуту
rate(import_rows_applied_total[5m]) * 60

# отклонено строк в минуту
rate(import_rejected_lines_total[5m]) * 60

# сколько часов назад у склада последний раз применился отчёт
(time() - max by (warehouse) (max_over_time(import_last_success_timestamp_seconds[7d]))) / 3600

# сколько заданий идёт сейчас (сумма по экземплярам; предел 20 — на экземпляр)
sum(spring_batch_job_active_seconds_count)

# среднее время шага
sum by (spring_batch_step_name) (rate(spring_batch_step_seconds_sum[5m]))
  / sum by (spring_batch_step_name) (rate(spring_batch_step_seconds_count[5m]))
```

Почему свои метрики, если у Spring Batch есть таймеры:
- исходы `BAD_NAME`, `FUTURE_DATE`, `FILE_NOT_FOUND`, `ALREADY_LOADED`, `IN_PROGRESS` наступают до запуска задания или без него, у Spring Batch их нет;
- статус задания `FAILED` не говорит, что делать. Исход `DATA_ERROR` — нужен новый файл от склада, `INFRA_ERROR` — Pub/Sub повторит сам;
- строк и складов в таймерах Spring Batch нет, а Н1 — про время на 2 000 строк.

Ряды `import_outcomes_total` для всех 11 исходов, ряды таймера `spring_batch_job_seconds` для `COMPLETED` и `FAILED` и ряды `spring_batch_step_seconds` для `loadStep` и `applyStep` создаются при старте с нулём. Иначе ряд появлялся бы сразу со значением первого события, и `increase()` в тревоге его не видел бы. Подробно — ADR-006.

Метрики Spring Batch, которые собираются, но на дашборд не вынесены: `spring_batch_item_read_seconds`, `spring_batch_item_process_seconds`, `spring_batch_chunk_write_seconds`. Они нужны для разбора медленной загрузки вглубь, их можно открыть в Explore.

## RED: HTTP-запросы на запуск загрузки

В режиме `service` каждая загрузка — это push-запрос Pub/Sub `POST /pubsub/push`. Pub/Sub повторяет доставку на любой ответ не 2xx, поэтому ошибки HTTP — это будущие повторы.

| | Метрика |
|---|---|
| **R**ate | `http_server_requests_seconds_count` |
| **E**rrors | `import_outcomes_total` по исходам с ответом не 2xx: `BAD_NAME`, `FUTURE_DATE`, `FILE_NOT_FOUND` — 400, `IN_PROGRESS` — 409, `INFRA_ERROR`, `LAUNCH_CONFLICT`, `SHUTTING_DOWN`, `STOPPED` — 503 |
| **D**uration | `http_server_requests_seconds_bucket`, границы 50 мс, 100 мс, 500 мс, 1 с, 5 с, 30 с, 60 с, 120 с, 300 с |

```promql
# Rate: запросов в секунду по URI, без служебных
sum by (uri) (rate(http_server_requests_seconds_count{uri!~"/actuator.*|/ready"}[5m]))

# Errors: ответы не 2xx по исходам
sum by (outcome) (rate(import_outcomes_total{outcome=~"BAD_NAME|FUTURE_DATE|FILE_NOT_FOUND|IN_PROGRESS|INFRA_ERROR|LAUNCH_CONFLICT|SHUTTING_DOWN|STOPPED"}[5m]))

# Duration: p95 времени ответа по URI
histogram_quantile(0.95, sum by (le, uri) (rate(http_server_requests_seconds_bucket[5m])))
```

Почему ошибки считаются по исходам, а не по `http_server_requests_seconds_count{status!~"2.."}`: ряд со статусом 400 появляется только с первой ошибкой и сразу равен 1, `rate()` первую ошибку после рестарта не видит. Счётчик исходов создан при старте с нулём. Обратная сторона: ответы, которые Spring отдаёт сам до `ImportService` (битый JSON тела, 404, 500), в исходы не попадают — их видно только по `http_server_requests_seconds_count{status!~"2.."}`.

Загрузка идёт в потоке запроса, поэтому время ответа близко ко времени загрузки файла. Граница 30 с — под Н1, верхние до 300 с — под большие файлы. p95 в примере считается по всем ответам `/pubsub/push`, и быстрые отказы (400) тянут его вниз: время именно загрузок смотрите по гистограмме `spring_batch_job_seconds` в бизнес-ряду.

## USE: ресурсы экземпляра

**U** — utilization, загрузка; **S** — saturation, насыщение; **E** — errors, ошибки. Где своей метрики нет, строка ссылается на метрику другого раздела: у потоков Tomcat насыщение и ошибки видны в RED.

| Ресурс | Метрики |
|---|---|
| CPU | **U:** `process_cpu_usage` — доля CPU контейнера (1 vCPU) |
| Память кучи | **U:** `jvm_memory_used_bytes{area="heap"} / jvm_memory_max_bytes{area="heap"}`<br>**S:** `rate(jvm_gc_pause_seconds_sum[5m])` — доля времени в паузах сборщика |
| Соединения с БД (HikariCP: 25 в режиме `service`) | **U:** `hikaricp_connections_active`<br>**S:** `hikaricp_connections_pending` — загрузки ждут соединения<br>**E:** `hikaricp_connections_timeout_total` |
| Потоки Tomcat (20) | **U:** `tomcat_threads_busy_threads / tomcat_threads_config_max_threads`<br>**S:** все потоки заняты — запросы ждут в очереди<br>**E:** ошибки — в RED |

Метрики потоков Tomcat появились после `server.tomcat.mbeanregistry.enabled=true` в [application-service.properties](batch-processing/src/main/resources/application-service.properties): без него Micrometer их не видит.

## Доступность

| Метрика | Зачем |
|---|---|
| `up{job="batch-processing"}` | Агент собрал метрики сервиса (1) или нет (0). По нему и по `absent(up{...})` — тревога `LoaderDown` |
| `scrape_duration_seconds` | Сколько длится сбор. Рост — сервис еле отвечает |
| `process_start_time_seconds` | Рестарты: на дашборде отметки «Рестарт сервиса» — первые 60 с жизни процесса |

## Правила для меток

Каждое новое значение метки — новый ряд в Prometheus. Поэтому в метки идут только ограниченные множества:

| Можно в метку | Нельзя в метку — только в логи |
|---|---|
| исход загрузки (11 значений) | путь файла |
| склад (десятки) | id запуска задания |
| шаблон URI (`/pubsub/push`) | полный URI запроса |
| имя задания и шага, статус | текст ошибки |

Ещё метки:
- общий тег `application=batch-processing` ставит сам сервис;
- агент добавляет `collector="prometheus-agent"` и `env="poc-local"`, чтобы в общем Prometheus было видно, откуда ряд.

## Тревоги

Три тревоги: `ImportJobFailed` (critical, дежурному), `ImportJobSlow` (warning, команде интеграции складов) и `LoaderDown` (critical, дежурному). Почему эти метрики и пороги, как устроены маршруты и подавление — [ADR-006](ADR-006-alerting.md). Что делать по каждой тревоге — README, раздел «Что делать по тревоге».

## Дашборд «Загрузка отчётов об остатках — Spring Batch»

Ставится сам при старте Grafana (provisioning), папка «Загрузка отчётов». Источник данных — основной Prometheus с явным `uid: prometheus-main`. Переменная `instance` — экземпляр сервиса. Счётчики показаны через `rate()` и `increase()`, а не сырыми значениями: сырой счётчик обнуляется при рестарте. Гистограммы — через `histogram_quantile`, gauge (CPU, куча, пул соединений, `up`) — как есть. Пропуски данных (сервис лежал) на графиках видны разрывом, а не соединены линией. На графиках два вида отметок: тревоги в состоянии firing и рестарты сервиса (первые 60 с после старта процесса).

| Ряд | Панели |
|---|---|
| Загрузки отчётов — то, что важно бизнесу | исходы за 24 ч (красные — отчёт не применён); исходы в минуту; идёт загрузок сейчас; последняя успешная загрузка склада; среднее время на 2 000 строк с линией 30 с; p95 и максимум длительности задания; строки в минуту (прочитано, применено, отклонено); среднее время шагов |
| HTTP: запросы на запуск загрузки (RED) | запросов в секунду; ответы не 2xx; p95 и среднее время ответа |
| Ресурсы экземпляра (USE) | CPU; куча; пул соединений с БД; потоки Tomcat; паузы сборщика мусора; `up` и время сбора (время сбора — на правой оси, в секундах) |
| Тревоги | тревоги сейчас (ряд `ALERTS`); история тревог за выбранный период |

## Данные логов

Метрики говорят, что что-то не так, логи — с каким файлом и что делать. Каждая строка лога — JSON в формате ECS (ADR-007). Что в ней важно для разбора:

| Поле | Где | Пример |
|---|---|---|
| `@timestamp`, `log.level`, `log.logger`, `message` | каждая строка | `INFO`, `com.example.batchprocessing.ImportService` |
| `service.name`, `service.version`, `service.environment` | каждая строка | `batch-processing`, `poc-local` |
| `import.file`, `import.warehouse`, `import.report_date`, `import.shift` | все строки загрузки одного файла (MDC) | `file:/data/generated/wh-bad/2026-12-05_1.csv`, `wh-bad`, `2026-12-05`, `1` |
| `import.outcome`, `import.http_status` | итог по файлу | `DATA_ERROR`, `200` |
| `event.outcome`, `import.action` | итог по файлу, ставит Logstash | `failure`, «запросить у склада исправленный файл» |
| `import.job_status`, `import.job_execution_id`, `import.rows_read`, `import.rows_applied`, `import.rows_rejected`, `event.duration` | итог задания | `COMPLETED`, `2000`, `1990`, `10`, длительность в наносекундах |
| `error.type`, `error.message`, `error.stack_trace` | строки с исключением | стек одним полем |
| `container.name` | каждая строка, ставит Filebeat | `msa5-task5-loader-1` |
| `trace.id`, `span.id`, `url.path`, `http.*` | задание 6 | разметка уже есть |

Строки WARN, ERROR, неразобранные и итоги неуспешных загрузок хранятся 30 дней (`batch-errors`), остальные — 7 дней (`batch-app`), DEBUG в Elasticsearch не попадает.
