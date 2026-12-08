# Задание 5. Мониторинг, оповещения и логи сервиса пакетной загрузки

Сервис из [задания 4](https://github.com/rozhkovsvyat/msa-project-5/tree/task-4) (ветка `task-4`, публикуется вместе со сдачей) загружает CSV-отчёты складов об остатках. Здесь к нему добавлены метрики, тревоги с письмами и централизованные логи. Всё поднимается одним `docker compose up` локально и переносится в облако без переделки приложения.

| Что | Где |
|---|---|
| Какие метрики собираем и почему, данные логов | [METRICS.md](METRICS.md) |
| Как отправляются метрики: Prometheus Agent, почему не JMX Exporter | [ADR-005](ADR-005-metrics.md) |
| Тревоги: правила Prometheus, Alertmanager, почта | [ADR-006](ADR-006-alerting.md) |
| Логи: Filebeat → Logstash → Elasticsearch → Kibana, формат ECS, версия Elastic | [ADR-007](ADR-007-logging.md) |
| C4: контейнеры To Be с мониторингом и логами, развёртывание стенда | [c4-container-to-be.png](c4-container-to-be.png), [c4-deployment.png](c4-deployment.png) (исходники `.puml` рядом) |
| Java-проект | [batch-processing/](batch-processing/), свои метрики — [ImportMetrics.java](batch-processing/src/main/java/com/example/batchprocessing/ImportMetrics.java) |
| docker compose: Prometheus, Grafana, ELK | [batch-processing/docker-compose.yml](batch-processing/docker-compose.yml) |
| Prometheus: агент, основной, правила, тесты правил | [prometheus/](batch-processing/prometheus/) |
| Alertmanager | [alertmanager/alertmanager.yml](batch-processing/alertmanager/alertmanager.yml) |
| Grafana: источник данных и дашборд | [grafana/](batch-processing/grafana/) |
| Filebeat, Logstash, шаблоны Elasticsearch, объекты Kibana | [filebeat/](batch-processing/filebeat/), [logstash/](batch-processing/logstash/), [elk-setup/](batch-processing/elk-setup/) |
| Сценарии с проверками | [run-scenarios.sh](batch-processing/run-scenarios.sh), вывод прогона — [run-scenarios.log](batch-processing/run-scenarios.log) |
| Сборка с тестами, тесты правил | [logs/build.log](batch-processing/logs/build.log), [logs/promtool-amtool.log](batch-processing/logs/promtool-amtool.log) |
| Скриншоты | [screenshots/](screenshots/) |

## Ответы на «Что нужно сделать»

### Проект мониторинга, логирования и оповещения: метрики, данные логов, диаграмма

- Метрики разбиты на четыре группы. Бизнес: исходы загрузок, время на 2 000 строк, строки, последняя успешная загрузка склада. RED по HTTP-запросам Pub/Sub. USE по CPU, памяти, пулу соединений и потокам. Доступность. У каждой метрики — зачем она и пример PromQL ([METRICS.md](METRICS.md)).
- Данные логов — поля ECS и свои поля `import.*`, по которым ищут файл, склад и исход ([METRICS.md](METRICS.md#данные-логов), [ADR-007](ADR-007-logging.md)).
- Диаграмма — [c4-container-to-be.png](c4-container-to-be.png): сервис загрузки, агент, основной Prometheus, Alertmanager, почта, Grafana, Filebeat, Logstash, Elasticsearch, Kibana. Для каждого — что он делает и какой компонент GCP встаёт на его место в облаке (строка «В GCP: …» в описании контейнера). Развёртывание стенда в Docker — [c4-deployment.png](c4-deployment.png).

### Развернуть Prometheus, Grafana и ELK в Docker Compose

Один файл [docker-compose.yml](batch-processing/docker-compose.yml), проект `msa5-task5`, 14 сервисов (таблица ниже). Версии последние на 07.12.2026: Prometheus 3.16.0, Alertmanager 0.35.1, Grafana 13.3.2, Elastic 9.6.0. У каждого сервиса `mem_limit`. Порты только на `127.0.0.1`. Нет `container_name`, поэтому стенд не конфликтует с другими проектами на машине. Пароли — в `.env` вне git, образец — [.env.example](batch-processing/.env.example).

### Отправка метрик через Prometheus Agent или JMX Exporter

Выбран Prometheus Agent: сервис отдаёт метрики Micrometer на `/actuator/prometheus`, рядом работает `prometheus --agent`, он пересылает ряды в основной Prometheus по remote write. JMX Exporter не используем по решению владельца. Почему: метрик Spring Batch в JMX нет, корзины гистограмм теряются, нужны правила переименования ([ADR-005](ADR-005-metrics.md#почему-не-jmx-exporter)). Сценарий 1: у агента цель `up`, в основном Prometheus 208 рядов сервиса с меткой `collector="prometheus-agent"`.

### Логирование Spring Batch-операций и отправка логов в Elasticsearch через Filebeat

- Сервис пишет каждую строку JSON в формате ECS (`logging.structured.format.console=ecs`).
- Во всех строках загрузки одного файла — `import.file`, `import.warehouse`, `import.report_date`, `import.shift` (MDC).
- В итоге по файлу — `import.outcome`. В итоге задания — счётчики строк и `event.duration`.
- Filebeat читает файлы логов Docker у контейнеров проекта с меткой `co.elastic.logs/enabled=true` и отправляет их в Logstash, а тот — в Elasticsearch ([ADR-007](ADR-007-logging.md)).

### Дашборды и работающие оповещения: выбрать и обосновать

- Дашборд Grafana ставится сам, источник данных — с явным `uid` ([METRICS.md](METRICS.md#дашборд-загрузка-отчётов-об-остатках--spring-batch)). Ряды: «Загрузки отчётов», «HTTP (RED)», «Ресурсы (USE)», «Тревоги», переменная `instance`.
- Тревоги — правила Prometheus и Alertmanager, а не Grafana Alerting. Правила лежат в репозитории, у них есть тесты `promtool`, Alertmanager группирует, разводит по важности и подавляет ([ADR-006](ADR-006-alerting.md)).
- Две основные тревоги:
  - `ImportJobFailed` (critical, дежурному) — отчёт не применён к остаткам;
  - `ImportJobSlow` (warning, команде) — нарушено Н1 «в среднем до 30 с на 2 000 строк».
- Третья, `LoaderDown`, — сервис недоступен.
- Письма уходят в Mailpit. `ImportJobSlow` и `LoaderDown` в прогоне прошли путь pending → firing → письмо → resolved → письмо RESOLVED. У `ImportJobFailed` нет `for`, она сразу firing → письмо → resolved → письмо RESOLVED.

### Централизованное логирование с ELK, логи в Kibana

- Logstash разбирает строки, отсеивает DEBUG, ставит `event.outcome` и `import.action` («что делать человеку») и раскладывает строки по двум потокам данных: `batch-errors` (WARN, ERROR и итоги неуспешных загрузок — 30 дней) и `batch-app` (остальное — 7 дней).
- Шаблоны, ILM и объекты Kibana ставятся сами.
- В Kibana есть представление данных «Логи сервиса загрузки» (`batch-*`), поиски «Итоги загрузок файлов» и «Логи сервиса загрузки», дашборд «Логи сервиса загрузки отчётов» (скриншоты 18–23).

## Стенд

| Сервис | Образ | Адрес на хосте | Что делает |
|---|---|---|---|
| `postgresdb` | `postgres:16-alpine` | — | Остатки, промежуточная таблица, `JobRepository` |
| `loader` | `batch-processing:task5` | http://127.0.0.1:18080 | Сервис загрузки, режим `service`: `POST /pubsub/push`, `/ready`, `/actuator/prometheus` |
| `app` | `batch-processing:task5` | — | Режим `cli` (профиль compose `cli`): один файл на запуск, как в задании 4 |
| `prometheus-agent` | `prom/prometheus:v3.16.0 --agent` | http://127.0.0.1:19091 | Собирает метрики сервиса каждые 15 с и пересылает их |
| `prometheus` | `prom/prometheus:v3.16.0` | http://127.0.0.1:19090 | Принимает ряды, хранит 15 дней, считает правила тревог |
| `alertmanager` | `prom/alertmanager:v0.35.1` | http://127.0.0.1:19093 | Группирует тревоги и шлёт письма |
| `mailpit` | `axllent/mailpit:v1.34.1` | http://127.0.0.1:18025 | Почтовый сервер-ловушка с веб-интерфейсом |
| `grafana` | `grafana/grafana:13.3.2` | http://127.0.0.1:13000 | Дашборд. Открывается без входа, только просмотр; вход `admin`, пароль из `.env` |
| `elasticsearch` | `elasticsearch:9.6.0` | http://127.0.0.1:19200 | Хранит логи, куча 512 МБ |
| `es-setup` | `curlimages/curl:8.17.0` | — | Один раз ставит ILM, разметку и шаблоны потоков |
| `logstash` | `logstash:9.6.0` | http://127.0.0.1:19600 (API) | Разбор, отсев, обогащение, раскладка по потокам; куча 256 МБ |
| `filebeat` | `filebeat:9.6.0` | — | Читает логи контейнеров проекта |
| `kibana` | `kibana:9.6.0` | http://127.0.0.1:15601 | Поиск и дашборд логов |
| `kibana-setup` | `curlimages/curl:8.17.0` | — | Один раз импортирует представление данных, поиски и дашборд |

Память после прогона (`docker stats --no-stream`, сценарий 11), лимит — `mem_limit`:

| Сервис | Память | Лимит |
|---|--:|--:|
| `loader` | 199 МиБ | 512 МиБ |
| `postgresdb` | 202 МиБ | 256 МиБ |
| `prometheus-agent` | 50 МиБ | 200 МиБ |
| `prometheus` | 84 МиБ | 400 МиБ |
| `alertmanager` | 27 МиБ | 100 МиБ |
| `mailpit` | 27 МиБ | 100 МиБ |
| `grafana` | 289 МиБ | 448 МиБ¹ |
| `elasticsearch` | 1 278 МиБ | 1 536 МиБ |
| `logstash` | 631 МиБ | 768 МиБ |
| `filebeat` | 46 МиБ | 200 МиБ |
| `kibana` | 959 МиБ | 1 400 МиБ |
| **Всего** | **около 3,8 ГБ** | |

¹ В прогоне лимит Grafana был 384 МиБ. 08.12.2026 он поднят до 448 МиБ: в задании 6 Grafana занимала 82–89 % от 384 МиБ (решение владельца). Проверка после подъёма: стенд поднят без прогона сценариев, все 11 сервисов healthy, перезапусков и остановок по памяти нет. После открытия дашборда за 1, 6 и 24 часа Grafana заняла 387 из 448 МиБ (86 %).

У Elasticsearch куча 512 МБ, остальное — память вне кучи и кэш файлов индекса, который ядро отдаёт по требованию. Лимит 1,5 ГБ оставляет запас (занято 83%): при лимите 1,2 ГБ сервис стоял у самого края. Лимиты Grafana и Kibana подняты по той же причине. Если стенд будет жить дольше или данных станет больше, лимиты этих трёх сервисов надо поднимать первыми.

### Как запустить

Нужны Docker с Compose v2, bash, curl и awk. На Windows подойдёт Git Bash. Docker-ВМ нужно около 4 ГБ свободной памяти.

```bash
cd task-5/results/batch-processing
cp .env.example .env                 # задать свои пароли
docker compose up -d --build         # сборка образа с тестами, стенд поднимается около минуты
./scripts/generate-data.sh           # файлы отчётов для сценариев → data/generated/ (в git не входят)
./run-scenarios.sh 2>&1 | tee run-scenarios.log   # около 35 минут: тревоги ждут свои окна
```

Отдельно:

```bash
# тесты правил тревог и проверка конфига Alertmanager
docker run --rm -v "$PWD/prometheus:/p:ro" --entrypoint promtool prom/prometheus:v3.16.0 test rules /p/tests/batch-processing-test.yml
docker run --rm -v "$PWD/alertmanager:/a:ro" --entrypoint amtool prom/alertmanager:v0.35.1 check-config /a/alertmanager.yml
# загрузить файл вручную, как push от Pub/Sub
curl -X POST http://127.0.0.1:18080/pubsub/push -H 'Content-Type: application/json' \
  -d '{"message":{"attributes":{"objectId":"wh-01/2026-11-30_1.csv"},"messageId":"m-1"},"subscription":"projects/poc/subscriptions/report-uploaded"}'
# режим cli; логи и такого короткого контейнера доходят до Kibana (сценарий 9)
docker compose run --rm app --inputFile=file:/data/wh-02/2026-12-04_1.csv
# остановить и удалить данные стенда
docker compose --profile cli down -v
```

## Сценарии

Вывод прогона целиком — [run-scenarios.log](batch-processing/run-scenarios.log), 38 проверок, все прошли (`ИТОГ: проверок не прошло — 0`), прогон 33 минуты. Стенд перед прогоном чистый (`down -v`), чтобы в окнах тревог не было старых загрузок.

| № | Сценарий | Что произошло |
|---|---|---|
| 1 | Стенд поднят с нуля (`down -v`, `up -d`) | 11 контейнеров работают, `es-setup` и `kibana-setup` завершились с кодом 0. У агента обе цели `up`: сервис загрузки и сам агент. В основном Prometheus 208 рядов сервиса с меткой `collector="prometheus-agent"`. Три правила тревог, health `ok`. Все 11 исходов, ряды таймера задания и шагов `loadStep`, `applyStep` для `COMPLETED` и `FAILED` есть с нулём ещё до первой загрузки (скриншоты 01–04) |
| 2 | Медленная загрузка: БД замедлена триггером на 20 мс на строку промежуточной таблицы, файл `wh-slow` на 2 000 строк | Загрузка шла 42 с и завершилась COMPLETED. Spring Batch записал задание в заранее созданный ряд: ряд успешных заданий один, значение 1. Среднее на 2 000 строк — 42,0 с при пороге 30 с. Через 10 с `ImportJobSlow` в pending, ждёт `for: 5m` (05) |
| 3 | Файл `wh-bad` с 12 ошибочными строками при лимите 10 и файл `wh-01/report.csv` с путём не по соглашению | Исходы DATA_ERROR (HTTP 200) и BAD_NAME (HTTP 400). `ImportJobFailed` в firing через 21 с, без `for` (06). Обе ошибки — одна группа в Alertmanager (07). Первое письмо дежурному — `[FIRING:1] critical: ImportJobFailed`: в него успела одна ошибка. Через минуту (`group_interval`) пришло `[FIRING:2]` с обеими (08) |
| 4 | `ImportJobSlow` держится 5 минут | Firing через 5 минут после pending (09). В Alertmanager в этот момент тревоги у обоих получателей: `ImportJobFailed` у `oncall`, `ImportJobSlow` у `batch-team` (10). Через 61 с (`group_wait` маршрута warning — 1 минута) письмо `[FIRING:1] warning: ImportJobSlow` команде `batch-team@`, а не дежурному (11). Дашборд Grafana в этот момент — 24 |
| 5 | Новых ошибок нет 5 минут | `ImportJobFailed` ушла, пришло письмо `[RESOLVED] critical: ImportJobFailed` (12) |
| 6 | `docker compose stop loader` | `LoaderDown` в firing через 91 с (`for: 1m`), письмо дежурному. `ImportJobSlow` в Alertmanager — `suppressed` по `inhibit_rules` (13, 14). После `start` сервис готов через 11 с, `LoaderDown` ушла через 30 с, через 10 с пришло письмо RESOLVED |
| 7 | Окно 15 минут после медленной загрузки прошло. Затем 6 обычных файлов по 2 000 строк, `wh-01` на 5 строк и суточный файл `wh-big` на 400 000 строк | `ImportJobSlow` ушла, пришло письмо `[RESOLVED] warning: ImportJobSlow`. Большой файл шёл 95,7 с — дольше 30 с, p95 по гистограмме — 96 с (корзина 60–120 с). Но среднее на 2 000 строк — 0,49 с, тревоги нет. Склад `wh-slow` после рестарта сервиса по-прежнему в таблице последних успешных загрузок (`max_over_time`). Прочитано и применено 412 005 строк. Писем за сценарии 2–7 — 7 (15, 16, 17) |
| 8 | Логи: режим `cli` с DEBUG, раскладка по потокам, обогащение, поля задания 6 | В выводе контейнера 32 строки, из них 5 DEBUG. В Elasticsearch 27, DEBUG нет: фильтр `drop` Logstash принял 5 событий и не пропустил ни одного. В `batch-app` 175 строк, все INFO. В `batch-errors` 16 WARN, 3 ERROR и 3 INFO — итоги неуспешных загрузок: DATA_ERROR, BAD_NAME и строка «Загрузка FAILED». Строка итога DATA_ERROR — с `event.outcome=failure` и `import.action` «запросить у склада исправленный файл». Отклонённых строк `wh-bad` 11 в `products_rejected` и 11 WARN в `batch-errors`: на 11-й ошибке лимит превышен, загрузка остановлена. Документ с плоским ключом `trace.id`, вложенными `url.path` и `http.*` находится поиском, типы — keyword и long; проверочный документ удалён (18–23) |
| 9 | Ручной запуск из README: `docker compose run --rm -T app` — контейнер живёт секунды, Docker сразу удаляет его вместе с файлом лога | В выводе 22 строки JSON, все 22 дошли до Elasticsearch через 11 с. В первом прогоне с настройками Filebeat по умолчанию не дошла ни одна: файл искался раз в 10 с, а контейнера к тому времени уже не было. Теперь поиск раз в секунду и дочитывание удалённого файла ([ADR-007](ADR-007-logging.md)) |
| 10 | Синтетические тревоги в API Alertmanager (`service="inhibit-check"`, настоящие не задеты): `ImportJobSlow`, потом `LoaderDown`, `ImportJobSlow` решается под подавлением, потом решается `LoaderDown` | Письмо FIRING по `ImportJobSlow` пришло через 61 с, затем она подавлена. После её решения письма RESOLVED нет ни через 6 минут, ни через 6 минут после того, как ушёл `LoaderDown`. RESOLVED по `LoaderDown` пришёл. Alertmanager не шлёт RESOLVED по тревоге, которая решилась под подавлением. Это риск в [ADR-006](ADR-006-alerting.md) |
| 11 | Состояние стенда | `docker compose ps -a`: 11 сервисов работают и healthy, `es-setup` и `kibana-setup` завершились с кодом 0. Память — `docker stats --no-stream`, таблица выше |

## Что делать по тревоге

На этот раздел ссылаются аннотации `runbook` всех правил и письма Alertmanager.

### ImportJobFailed

Отчёт склада не применён к остаткам. В письме — исход (`outcome`).

1. Kibana → дашборд «Логи сервиса загрузки отчётов» или поиск «Итоги загрузок файлов», фильтр `import.outcome : "<исход из письма>"`. В строке итога — файл (`import.file`), склад и что делать (`import.action`).
2. По исходу:
   - `DATA_ERROR` — ошибочных строк больше лимита (10), остатки не изменены. Строки с ошибками есть в `batch-errors` (WARN «Отклонена строка …», фильтр по `import.file`) и в таблице `products_rejected`. Передать список складу и запросить исправленный файл.
   - `BAD_NAME`, `FUTURE_DATE` — путь или дата файла не по соглашению `<склад>/<ГГГГ-ММ-ДД>_<смена>.csv`. Путь задаёт ERP: завести задачу на ERP или склад. Файл с правильным именем загрузится сам.
   - `FILE_NOT_FOUND` — файла нет по пути из уведомления. Проверить хранилище и права сервиса на чтение.
   - `INFRA_ERROR` (3 и больше за 10 минут) — сбой БД или соединения. Pub/Sub повторяет сам, загрузка продолжится с последнего коммита. Смотреть ERROR в `batch-errors` (`error.type`, `error.message`), в Grafana — панель «Пул соединений с БД», и доступность PostgreSQL. Если сообщение исчерпало повторы, оно в топике недоставленных: после устранения сбоя отправить его снова.
3. Тревога уходит сама через 5–10 минут без новых ошибок, приходит письмо RESOLVED. Исправленный файл проверить по исходу `COMPLETED` в Kibana.

### ImportJobSlow

Среднее время на 2 000 строк за 15 минут больше 30 с, держится 5 минут.

1. Grafana, ряд «Загрузки отчётов»: «Среднее время на 2 000 строк» и «Среднее время шагов». Где задержка: в `loadStep` (чтение, проверка, лояльность, запись в промежуточную таблицу) или в `applyStep` (перенос в остатки).
2. Ряд «Ресурсы»: пул соединений (`ждут соединения` > 0 — БД или пул насыщены), потоки Tomcat, CPU, паузы сборщика мусора.
3. PostgreSQL: блокировки и медленные запросы (`pg_stat_activity`), автоочистка таблиц.
4. Если вырос сам поток загрузок, добавить экземпляры. В Cloud Run — поднять `max-instances`.

### LoaderDown

Prometheus-агент не может собрать метрики сервиса дольше минуты, или ряда `up` нет совсем.

1. `docker compose ps loader` и `docker compose logs --tail 100 loader`. В облаке — состояние ревизии Cloud Run. В Kibana — последние ERROR сервиса.
2. Проверить сам агент: http://127.0.0.1:19091/targets. Если агент не работает, тревога пришла по `absent(up)`, а сервис может быть жив.
3. Поднять сервис. Сообщения Pub/Sub ждут в подписке до 7 дней и будут доставлены после подъёма.
4. Пока горит `LoaderDown`, письма `ImportJobFailed` и `ImportJobSlow` этого сервиса не шлются (`inhibit_rules`).

## Что исправлено в шаблоне

Шаблон `task-5/initial` взят как отправная точка. Приложение — из задания 4, к нему добавлены метрики и логи.

| Что было в шаблоне | Чем мешало | Как сделано здесь |
|---|---|---|
| В приложении нет `spring-boot-starter-actuator` и веб-сервера, задание выполнялось при старте, и процесс выходил | Эндпоинта `/actuator/prometheus` не было, а процесс заканчивался раньше первого опроса | Actuator, режим `service` из задания 4 (долгоживущий процесс с HTTP) ([ADR-005](ADR-005-metrics.md)) |
| Prometheus опрашивал `host.docker.internal:8080` | Это порт хоста, а не контейнера сервиса. На машине, где делалось задание, там отвечал чужой Airflow | Цель `loader:8080` в сети compose |
| Нет правил тревог и Alertmanager | Оповещений не было | Правила с тестами `promtool`, Alertmanager, Mailpit |
| Наружу открыты `env`, `beans`, `mappings`, `health` с `show-details=always` | По `env` видны настройки и пароли | Открыты только `health`, `info`, `prometheus` |
| `SimpleMeterRegistry` вручную в глобальном реестре (задание 4) | Метрики Spring Batch не попадали бы в Prometheus | Убран, Spring Boot сам добавляет реестр Prometheus |
| Источник данных Grafana без `uid`, дашборд ссылается на `PBFA97CFB590B2093` | Панели дашборда «datasource not found» | `uid: prometheus-main` в источнике и в каждой панели |
| Дашборд из одной панели — CPU процесса | Ни задания, ни ошибок, ни HTTP на нём не видно | Дашборд из 19 панелей в 4 рядах: бизнес, RED, USE, тревоги. Счётчики — через `rate`/`increase`, гистограммы — через `histogram_quantile`; CPU, куча и пул соединений — gauge, они показаны как есть |
| `app` зависит от несуществующего сервиса `filebeat1` | `docker compose up` падал сразу | Зависимости по `condition: service_healthy` |
| `openjdk:24-slim`, в образ копируется заранее собранный jar | Образы `openjdk` устарели и не обновляются, Java 24 — не LTS, а проект собирается под Java 17 | `eclipse-temurin:17-jre`, сборка с тестами внутри Dockerfile (задание 4) |
| Filebeat 7.17, вход `type: docker` с `ids: "*"` | Читал логи всех контейнеров хоста. Вход `docker` устарел, в 9.0 выключен | Filebeat 9.6.0, `filestream` с парсером `container`, только контейнеры проекта с меткой |
| Logstash печатал каждое событие в stdout (`rubydebug`), Filebeat читал stdout всех контейнеров | Логи шли по кругу: событие → вывод Logstash → Filebeat → снова Logstash | Вывода в stdout нет, Filebeat читает только контейнеры с меткой |
| Elastic 7.17.28 | Поддержка закончилась 15.01.2026 | 9.6.0 ([ADR-007](ADR-007-logging.md#версия-elastic)) |
| Индексы `filebeat-7.17-<дата>` без шаблона и срока хранения | Типы полей угадывал Elasticsearch, старые индексы не удалялись | Потоки данных, явная разметка, ILM 7 и 30 дней |
| `logback-spring.xml` со своей JSON-разметкой, `callerData`, без `spring.application.name` | Поля не ECS, имя приложения пустое, `callerData` дорогой | ECS, встроенный в Spring Boot; файл не нужен |
| `logging.level.com.ivanfranchin.moviesapi=DEBUG` | Логгер чужого проекта | Убран |
| `container_name` у всех сервисов, порты на всех интерфейсах, открыт 9300 | Конфликт с другими проектами на машине, Elasticsearch и Kibana без входа видны из сети | Без `container_name`, порты только на `127.0.0.1`, 9300 не открыт |
| `version: "3.8"`, `postgres` без тега | Поле устарело, версия базы меняется сама | Без `version`, `postgres:16-alpine` |
| `.env` с паролем в git, пароль `123456` в `application.properties` | Секреты в репозитории | `.env` вне git, образец `.env.example`, пароль только из окружения |
| Драйвер `postgresql:42.2.5` (2018), лишний `mysql-connector-j` | Известные уязвимости старого драйвера | Версия драйвера из Spring Boot (задание 4), MySQL не нужен |
| `platform: linux/amd64` у Elasticsearch | На ARM — медленная эмуляция | Убран |
| Опечатки: `filebnat`, `batch-processin`, `loggins.metrice.enabled`, путь `task-4/...` в README шаблона | Неверное имя образа и настройка, которую Filebeat не знает | Исправлено в новых конфигах |

## Что изменено в приложении

Список для слияния с заданием 6:

| Файл | Изменение |
|---|---|
| [build.gradle](batch-processing/build.gradle) | `spring-boot-starter-actuator`, `micrometer-registry-prometheus` |
| [application.properties](batch-processing/src/main/resources/application.properties) | `spring.application.name=batch-processing`, `logging.structured.format.console=ecs`, `logging.structured.ecs.service.environment=poc-local`, `spring.main.banner-mode=off`, открытые эндпоинты, общий тег `application`, границы гистограмм `spring.batch.job` (5…600 с) и `http.server.requests` (50 мс…300 с); пароль БД убран — только из окружения |
| [application-service.properties](batch-processing/src/main/resources/application-service.properties) | `server.tomcat.mbeanregistry.enabled=true` — метрики потоков Tomcat |
| [BatchProcessingApplication.java](batch-processing/src/main/java/com/example/batchprocessing/BatchProcessingApplication.java) | Убран `SimpleMeterRegistry` |
| [ImportMetrics.java](batch-processing/src/main/java/com/example/batchprocessing/ImportMetrics.java) | Новый: исходы, строки, отклонённые строки, последняя успешная загрузка склада; заранее созданные ряды таймеров Spring Batch — задания и шагов `loadStep`, `applyStep` |
| [BatchConfiguration.java](batch-processing/src/main/java/com/example/batchprocessing/BatchConfiguration.java) | Фильтр дубля long task timer `spring.batch.job.active` (иначе WARN реестра Prometheus в первом задании); `ImportMetrics` в `RejectedLineRecorder`. Реестр наблюдений заданию и шагам передаёт автонастройка actuator, своего пост-процессора нет |
| [ImportService.java](batch-processing/src/main/java/com/example/batchprocessing/ImportService.java) | MDC `import.file`, `import.warehouse`, `import.report_date`, `import.shift`; итог по файлу с `import.outcome` и `import.http_status`; метрики исхода и строк; неожиданное исключение — итог `INFRA_ERROR`, а не HTTP 500 без итога |
| [JobCompletionNotificationListener.java](batch-processing/src/main/java/com/example/batchprocessing/JobCompletionNotificationListener.java) | Итог задания парами ключ-значение: `import.job_status`, `import.rows_*`, `event.duration` |
| [RejectedLineRecorder.java](batch-processing/src/main/java/com/example/batchprocessing/RejectedLineRecorder.java) | Счётчик отклонённых строк |
| [ImportMetricsTest.java](batch-processing/src/test/java/com/example/batchprocessing/ImportMetricsTest.java) | Новый, 6 тестов: в том числе ряды задания и шагов Spring Batch с нулём |
| [ImportServiceUnexpectedErrorTest.java](batch-processing/src/test/java/com/example/batchprocessing/ImportServiceUnexpectedErrorTest.java) | Новый: неожиданное исключение даёт итог `INFRA_ERROR` и счётчик исхода |
| [SpringBatchPrometheusMetersTest.java](batch-processing/src/test/java/com/example/batchprocessing/SpringBatchPrometheusMetersTest.java) | Новый: метры Spring Batch в реестре Prometheus. Без фильтра воспроизводится WARN о `spring.batch.job.active`, с фильтром все метры регистрируются. На прогоне стенда тестов 36, все прошли ([logs/build.log](batch-processing/logs/build.log)) |
| [ObjectIds.java](batch-processing/src/main/java/com/example/batchprocessing/ObjectIds.java), [ObjectIdsTest.java](batch-processing/src/test/java/com/example/batchprocessing/ObjectIdsTest.java), [ImportServicePathTest.java](batch-processing/src/test/java/com/example/batchprocessing/ImportServicePathTest.java) | Ревью 08.12: проверка пути файла белым списком и каноническим путём внутри бакета, +20 тестов. Всего тестов 56, все прошли; стенд после этой правки не перезапускался |

## Ограничения

- Режим `cli` метрик не отдаёт: процесс живёт около 7 с, pull его не поймает. Для Cloud Run job — Pushgateway или OTLP ([ADR-005](ADR-005-metrics.md#режим-cli)). Логи `cli` собираются (сценарий 8).
- Безопасность Elastic, Prometheus и Alertmanager на стенде выключена, порты только на `127.0.0.1` ([ADR-007](ADR-007-logging.md#безопасность-стенда)).
- Filebeat читает `docker.sock` от root ([ADR-007](ADR-007-logging.md#безопасность-стенда)).
- Путь файла из push-запроса и режима cli проверяется белым списком сегментов и каноническим путём внутри бакета (`ObjectIds`). Это закрывает обход через `%2e%2e`, найденный ревью 08.12.2026.
- `ImportJobSlow` считает среднее время на 2 000 строк, а не p95 длительности задания: так записано Н1, а длительность зависит от размера файла ([ADR-006](ADR-006-alerting.md#почему-в-медленно-не-p95-длительности-задания)).
- Медленную загрузку на стенде делает триггер в БД (20 мс на строку промежуточной таблицы): на машине разработчика 2 000 строк идут около секунды.

## Скриншоты

| № | Что видно |
|---|---|
| [01](screenshots/01-agent-targets.png) | Цели Prometheus-агента: сервис загрузки и сам агент — up |
| [02](screenshots/02-prometheus-targets.png) | Цели основного Prometheus: сам Prometheus и Alertmanager |
| [03](screenshots/03-prometheus-remote-write.png) | Remote write: в основном Prometheus ряды сервиса с метками `collector` и `env` от агента — 253 ряда (снято после прогона, поэтому рядов больше, чем 208 в сценарии 1), `up` = 1 |
| [04](screenshots/04-prometheus-rules.png) | Правила тревог: три правила, health ok |
| [05](screenshots/05-prometheus-importjobslow-pending.png) | `ImportJobSlow` в pending, ждёт `for: 5m` |
| [06](screenshots/06-prometheus-importjobfailed-firing.png) | `ImportJobFailed` firing по исходам DATA_ERROR и BAD_NAME |
| [07](screenshots/07-alertmanager-importjobfailed-group.png) | Alertmanager: группа `ImportJobFailed` у получателя `oncall` |
| [08](screenshots/08-mailpit-importjobfailed-firing.png) | Письмо `[FIRING:2] critical: ImportJobFailed` в Mailpit |
| [09](screenshots/09-prometheus-importjobslow-firing.png) | `ImportJobSlow` firing |
| [10](screenshots/10-alertmanager-two-receivers.png) | Alertmanager: тревоги у двух получателей — `ImportJobFailed` у `oncall`, `ImportJobSlow` у `batch-team` |
| [11](screenshots/11-mailpit-importjobslow-firing.png) | Письмо `[FIRING:1] warning: ImportJobSlow` команде |
| [12](screenshots/12-mailpit-importjobfailed-resolved.png) | Письмо `[RESOLVED] critical: ImportJobFailed` |
| [13](screenshots/13-prometheus-loaderdown-firing.png) | `LoaderDown` firing |
| [14](screenshots/14-alertmanager-loaderdown-inhibits-slow.png) | Alertmanager: `LoaderDown` активна, `ImportJobSlow` подавлена (Inhibited) |
| [15](screenshots/15-mailpit-inbox.png) | Все 7 писем сценариев 2–7 (снято до синтетических тревог сценария 10) |
| [16](screenshots/16-grafana-dashboard.png) | Дашборд Grafana целиком за время прогона |
| [17](screenshots/17-grafana-business-row.png) | Ряд «Загрузки отчётов» крупно |
| [18](screenshots/18-kibana-import-results.png) | Kibana Discover, поиск «Итоги загрузок файлов» с фильтром `event.outcome:failure`: DATA_ERROR и BAD_NAME с действием |
| [19](screenshots/19-kibana-all-logs.png) | Kibana Discover, поиск «Логи сервиса загрузки»: все строки загрузки `wh-bad` — итог, превышение лимита, отклонённые строки |
| [20](screenshots/20-kibana-dashboard.png) | Дашборд Kibana «Логи сервиса загрузки отчётов» |
| [21](screenshots/21-kibana-data-streams.png) | Потоки данных `batch-app` и `batch-errors` с политиками ILM |
| [22](screenshots/22-kibana-index-templates.png) | Шаблоны индексов `batch-app` и `batch-errors` |
| [23](screenshots/23-kibana-ilm-policies.png) | Политики ILM `batch-app-7d` и `batch-errors-30d` |
| [24](screenshots/24-grafana-dashboard-alerts-firing.png) | Дашборд Grafana, когда горят `ImportJobFailed` и `ImportJobSlow`: таблица тревог и отметки firing на графиках |
| [25](screenshots/25-promtool-amtool.png) | `promtool test rules` (13 случаев), `promtool check rules`, `amtool check-config` |
| [26](screenshots/26-build-tests.png) | Тесты Gradle в сборке образа: 36 тестов прошли (+20 тестов после ревью 08.12, скриншот не переснят) |
