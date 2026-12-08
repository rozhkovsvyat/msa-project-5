# ADR-005. Метрики сервиса пакетной загрузки: Micrometer, Prometheus Agent и основной Prometheus

### **Название задачи:** как сервис пакетной загрузки отчётов (задание 4) отдаёт метрики и как они попадают в Prometheus
### **Автор:** Святослав Рожков
### **Дата:** 07.12.2026
### **Статус:** принято. Вариант выбран владельцем 07.12.2026: «Prometheus Agent», JMX Exporter не используем.

Какие метрики собираем и почему — [METRICS.md](METRICS.md). Тревоги — [ADR-006](ADR-006-alerting.md), логи — [ADR-007](ADR-007-logging.md). Схема — [c4-container-to-be.png](c4-container-to-be.png).

### **Контекст**

Сервис из [задания 4](https://github.com/rozhkovsvyat/msa-project-5/tree/task-4) (ветка `task-4`, публикуется вместе со сдачей) работает в двух режимах:
- `service` — долгоживущий процесс с HTTP: принимает push-запросы Pub/Sub (`POST /pubsub/push`), в облаке это Cloud Run service. Загрузки идут в потоке запроса, на экземпляр — до 20 одновременно;
- `cli` — один файл на запуск контейнера, процесс живёт около 7 с (Cloud Run job для редких больших файлов).

Условие задания: «реализовать отправку метрик Spring Batch-приложением через Prometheus Agent или JMX Exporter». Шаблон `task-5/initial` уже шёл через Micrometer: `micrometer-registry-prometheus` в зависимостях, Prometheus опрашивает `/actuator/prometheus`. Но работать это не могло: в шаблоне нет `spring-boot-starter-actuator` и веб-сервера, то есть нет самого эндпоинта, а задача выполнялась при старте, и процесс выходил раньше первого опроса.

Spring Batch 5.2 сам пишет метрики в Micrometer: таймеры `spring.batch.job`, `spring.batch.step`, `spring.batch.item.read`, `spring.batch.item.process`, `spring.batch.chunk.write` и счётчик активных заданий `spring.batch.job.active`.

### **Требования**

| # | Требование | Откуда |
|---|---|---|
| М1 | Метрики самого задания: исход, длительность, шаги, строки | условие задания 5, урок «Prometheus и Grafana» |
| М2 | Метрики HTTP по RED и ресурсов по USE | урок «Мониторинг и логирование» |
| М3 | Длительность — гистограммой: её можно складывать по экземплярам и считать перцентили в PromQL | урок 2, документация Prometheus |
| М4 | Буквально выполнить «через Prometheus Agent или JMX Exporter» | условие задания 5 |
| М5 | Схема переносится в облако без переделки приложения | условие: «компания сможет применить в облачной инфраструктуре» |
| М6 | Не ломать приложение задания 4: тесты и сценарии остаются | задание 4 |

### **Решение**

**Приложение отдаёт метрики через Micrometer на `/actuator/prometheus`. Рядом работает Prometheus в режиме агента: он собирает метрики и пересылает их (remote write) в основной Prometheus, где хранятся ряды и считаются тревоги.**

```
loader:8080/actuator/prometheus ──pull 15 с──▶ prometheus-agent ──remote write──▶ prometheus ──▶ alertmanager
                                                (--agent: WAL, без запросов                (ряды 15 дней,
                                                 и правил)                                  правила, Grafana)
```

Что сделано в приложении:
1. Зависимости `spring-boot-starter-actuator` и `micrometer-registry-prometheus` ([build.gradle](batch-processing/build.gradle)).
2. Наружу открыты только `health`, `info`, `prometheus`. Шаблон открывал ещё `env`, `beans`, `mappings` — по ним видны настройки и пароли.
3. Гистограмма длительности задания с границами 5, 10, 30, 60, 120, 300 и 600 с: граница 30 с — требование Н1 «отчёт на 2 000 строк в среднем до 30 с», верхняя — чтобы p95 большого файла (~1,6 мин) не упирался в последнюю корзину. Гистограмма HTTP-запросов с границами 50 мс…300 с: загрузка идёт в потоке запроса ([application.properties](batch-processing/src/main/resources/application.properties)).
4. Таймеры `spring.batch.job` и `spring.batch.step` Spring Batch 5.2 создаёт только через Micrometer Observation. Реестр наблюдений заданию и шагам передаёт пост-процессор `BatchObservabilityBeanPostProcessor`, его регистрирует автонастройка actuator (`BatchObservationAutoConfiguration` в `spring-boot-actuator-autoconfigure-3.5.3`). Своего бина нет: первая версия его дублировала, ревью задания 6 это нашло. Ещё одна правка — фильтр метров в [BatchConfiguration.java](batch-processing/src/main/java/com/example/batchprocessing/BatchConfiguration.java). Spring Batch сам создаёт long task timer `spring.batch.job.active` с тегом `spring.batch.job.active.name`, а обработчик наблюдений следом создаёт второй с тем же именем и другими тегами. Реестр Prometheus второй отвергал с WARN «The meter (spring.batch.job.active) registration has failed». Фильтр убирает дубль обработчика, тест `SpringBatchPrometheusMetersTest` воспроизводит WARN без фильтра и проверяет, что с фильтром все метры Spring Batch регистрируются.
5. Свои метрики — то, чего нет в Spring Batch ([ImportMetrics.java](batch-processing/src/main/java/com/example/batchprocessing/ImportMetrics.java)): исходы файлов `import_outcomes_total{outcome}`, прочитанные, применённые и отклонённые строки, время последней успешной загрузки склада. Все исходы создаются при старте с нулём. Так же заранее создаются ряды таймеров Spring Batch для успешных и упавших заданий и шагов `loadStep`, `applyStep`: иначе первое задание после старта не попало бы в `increase()` тревоги и в `rate()` панели времени шагов (почему — [ADR-006](ADR-006-alerting.md)).
6. Убран `SimpleMeterRegistry`, который задание 4 вручную добавляло в глобальный реестр. Теперь Spring Boot сам добавляет туда реестр Prometheus, и таймеры Spring Batch попадают в `/actuator/prometheus`.
7. Общий тег `application=batch-processing`.

Что сделано в стенде ([docker-compose.yml](batch-processing/docker-compose.yml)):
- `prometheus-agent` — `prom/prometheus:v3.16.0 --agent`, конфиг [prometheus/agent.yml](batch-processing/prometheus/agent.yml). Собирает `loader:8080` каждые 15 с, к рядам добавляет метки `collector="prometheus-agent"` и `env="poc-local"`;
- `prometheus` — тот же образ с `--web.enable-remote-write-receiver`, конфиг [prometheus/prometheus.yml](batch-processing/prometheus/prometheus.yml). Хранит ряды 15 дней, считает правила, отправляет тревоги в Alertmanager.

Адрес цели — `loader:8080` в сети compose. В шаблоне был `host.docker.internal:8080`: так Prometheus ходил бы на порт хоста, а на машине разработчика он может быть занят другим сервисом. На машине, где делалось задание, там отвечал чужой Airflow.

#### Почему агент, а не один Prometheus

Буквальное «Prometheus Agent» из условия — это режим Prometheus `--agent` (появился в 2.32, в 3.x — обычный флаг). Агент только собирает метрики и пересылает их. Запросов, правил и долгого хранения у него нет, только журнал WAL до отправки. Такое разделение нужно в облаке:
- сбор идёт рядом с сервисом, в его сети;
- хранилище, тревоги и Grafana — общие для всех сервисов, в другом месте.

В GCP на месте агента — сборщик Managed Service for Prometheus или OpenTelemetry Collector, на месте основного Prometheus — Managed Service for Prometheus. Приложение при этом не меняется (М5): оно так же отдаёт `/actuator/prometheus`.

Цена: ещё один контейнер (56 МиБ на стенде после прогона, замер — в README) и задержка на пересылку — секунды.

#### Почему не JMX Exporter

Решение владельца — не использовать. Доводы:

1. Метрик Spring Batch в JMX нет. Spring Batch пишет их в Micrometer, а в JMX они попадут, только если добавить `micrometer-registry-jmx`. Получается цепочка Micrometer → JMX → экспортёр → Prometheus вместо прямой Micrometer → Prometheus.
2. На этом пути теряются корзины гистограммы: в JMX их нет. В лучшем случае экспортёр получит готовые перцентили одного экземпляра, а их нельзя складывать по экземплярам. Долю загрузок дольше 30 с по всем экземплярам из них не посчитать (М3).
3. Имена MBean надо переписывать в имена Prometheus правилами экспортёра (`rules` с регулярками). Это отдельный файл, который ломается при обновлении библиотек.
4. Нужны ещё jar-агент, `-javaagent` в команде запуска и порт. В режиме `cli` агент умирает вместе с процессом через 7 с — выигрыша нет.
5. JMX Exporter хорош для того, что умеет только JMX: Kafka, Cassandra, старые Java-сервисы без Micrometer. У Spring Boot 3 есть Micrometer, он и есть родной путь.

#### Режим cli

Короткий процесс pull не поймает: он заканчивается раньше опроса. В POC показ и тревоги работают на режиме `service`: это основной режим из задания 4, отчёты смен идут через него. Для `cli` (Cloud Run job, редкие большие файлы) в облаке два пути:
- Pushgateway: итог задания отправляется в конце (`management.prometheus.metrics.export.pushgateway.enabled=true`). Документация Prometheus допускает его как раз для итога пакетной задачи уровня сервиса;
- отправка по OTLP в OpenTelemetry Collector.

В POC ни один не сделан: это вне показа задания 5.

### **Альтернативы**

| Вариант | Плюсы | Минусы | Итог |
|---|---|---|---|
| А. Micrometer и `/actuator/prometheus`, Prometheus опрашивает сервис сам | Стандарт Spring Boot, две зависимости. Все метрики Spring Batch, HTTP, JVM, HikariCP, гистограммы | Буквально это не «Agent или JMX Exporter». Сбор и хранение в одном процессе | Основа выбранного варианта |
| Б. JMX Exporter (java-агент) | Буквально по условию, код не меняется | См. «Почему не JMX Exporter»: нет метрик Spring Batch без JMX-реестра, нет гистограмм, правила переименования, лишний порт | Отклонён, решение владельца |
| **В. А плюс Prometheus в режиме агента и remote write** | Буквально «Prometheus Agent». Разделение сбора и хранения, как в облаке. Приложение то же, что в А | Ещё контейнер. Агент не отвечает на запросы и не считает тревоги — это делает основной Prometheus | **Выбран** |
| Г. Pushgateway | Ловит короткие процессы (`cli`) | Ряды в нём не устаревают, `up` показывает Pushgateway, а не задачу. По документации — только для итога пакетной задачи уровня сервиса | Для `cli` в облаке, в POC не сделан |
| Д. OTLP: Micrometer OTLP registry → OpenTelemetry Collector → Prometheus | Один протокол для метрик, трасс и логов. Collector умеет и pull, и push | Ещё один компонент со своим конфигом. Условие и уроки говорят о Prometheus | Возможный следующий шаг вместе с трейсингом (задание 6) |
| Е. Встроенный OTLP-приёмник Prometheus (`--web.enable-otlp-receiver`) | Без Collector | Push из каждого экземпляра, нет `up` и сведений о цели | Отклонён |

### **Недостатки, ограничения, риски**

| Риск | Что делаем |
|---|---|
| Агент упал — метрик в основном Prometheus нет, а `up` сервиса не 0, а пропал | Тревога `LoaderDown` срабатывает и по `absent(up{job="batch-processing"})` (ADR-006), тест promtool есть |
| Разрыв связи агент → основной Prometheus | Агент держит данные в WAL и дошлёт их. В POC не проверялось |
| Метки с большим числом значений раздуют ряды | В метки идут только ограниченные множества: исход (11 значений), склад (десятки), шаблон URI. Путь файла и id запуска — только в логах (ADR-007) |
| Режим `cli` без метрик | Описан выше; показ — на `service` |
| `/actuator/prometheus` открыт без входа | В сети compose и на 127.0.0.1. В Cloud Run — только для сборщика: отдельный порт управления или вход через IAM |

### Источники

- Spring Boot 3.5: [Metrics](https://docs.spring.io/spring-boot/3.5/reference/actuator/metrics.html), [Endpoints](https://docs.spring.io/spring-boot/3.5/reference/actuator/endpoints.html).
- Spring Batch 5.2: [Monitoring and metrics](https://docs.spring.io/spring-batch/reference/5.2/monitoring-and-metrics.html).
- Prometheus: [режим агента](https://prometheus.io/blog/2021/11/16/agent/), [флаги командной строки](https://prometheus.io/docs/prometheus/latest/command-line/prometheus/), [remote write](https://prometheus.io/docs/prometheus/latest/configuration/configuration/#remote_write), [When to use the Pushgateway](https://prometheus.io/docs/practices/pushing/), [Histograms](https://prometheus.io/docs/practices/histograms/).
- [JMX Exporter](https://github.com/prometheus/jmx_exporter).
- Урок спринта 5 «Сбор и визуализация метрик с помощью Prometheus и Grafana».
