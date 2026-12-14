# Задание 3. Distributed Scheduling с Kubernetes CronJob

Каждый день в 20:00 по Москве CronJob `shipments-export` запускает Job. Под этой Job выгружает таблицу `shipments` из БД аналитиков по перевозкам в CSV и кладёт файл в хранилище выгрузок.

Выгрузка — один скрипт на Python без фреймворка пакетной обработки: готовый инструмент (Spring Batch, Airflow) добавил бы платформу и метаданные запусков ради одной таблицы и одного запуска в сутки, а потоковая выгрузка целиком помещается в сотню строк. Расписание, повторы и наблюдение за запуском даёт сам Kubernetes.

Пять сценариев прогнаны в MiniKube на чистом стенде 03.12.2026, все проверки `OK`. Полный вывод — [run-scenarios.log](run-scenarios.log). В его начале — версия Kubernetes (сервер 1.37.0, клиент 1.36.3) и настройки CronJob в кластере.

| Что | Где |
|---|---|
| Образ задачи выгрузки | [exporter/Dockerfile](exporter/Dockerfile), код — [exporter/export_table.py](exporter/export_table.py) |
| CronJob | [k8s/30-shipments-export-cronjob.yaml](k8s/30-shipments-export-cronjob.yaml) |
| Настройки задачи и хранилище выгрузок | [k8s/20-shipments-export-config.yaml](k8s/20-shipments-export-config.yaml) |
| БД аналитиков для стенда | [k8s/10-analytics-db.yaml](k8s/10-analytics-db.yaml), схема и данные — [k8s/analytics-db-init/](k8s/analytics-db-init/) |
| Применение всего разом | [k8s/kustomization.yaml](k8s/kustomization.yaml) |
| Под для просмотра хранилища на стенде | [k8s/demo/exports-viewer.yaml](k8s/demo/exports-viewer.yaml); ставится сценариями, в kustomization не входит |
| Оповещения | [monitoring/shipments-export-alerts.yml](monitoring/shipments-export-alerts.yml), тесты — [.test.yml](monitoring/shipments-export-alerts.test.yml) |
| Сценарии и их проверка | [run-scenarios.sh](run-scenarios.sh), вывод — [run-scenarios.log](run-scenarios.log) |
| Демонстрация | [screenshots/](screenshots/) |

## Как работает

1. В 20:00 по Москве контроллер CronJob создаёт Job `shipments-export-<время>`, Job создаёт под.
2. Под подключается к БД учёткой `analytics_export`: у неё есть только право чтения.
3. Под выгружает перевозки за отчётные сутки — текущее состояние строк, у которых последнее изменение (`updated_at`) попало в окно.
4. Строки идут потоком: `COPY (SELECT …) TO STDOUT` пишется в файл блоками. Память не зависит от числа строк.
5. Результат — `/exports/shipments/dt=<дата>/shipments.csv` и рядом `_SUCCESS`.
   - В `_SUCCESS` записаны окно, число строк, размер и sha256.
   - Файл пишется во временный и затем переименовывается; после публикации файла тем же способом публикуется новая отметка. Читатель не видит недописанный файл и не остаётся без отметки.
   - Загрузчик аналитиков берёт папку, только когда в ней есть `_SUCCESS`.
6. Под завершается с кодом 0, 1 или 2. Kubernetes отмечает Job как `Complete` или `Failed` и хранит последние запуски вместе с логами.

Логи — строки JSON (`export_started`, `export_finished`, `export_failed`). Их можно собирать в любую систему логов без разбора текста.

### Окно выгрузки

- **Границы.** Окно — `[вчера 19:45; сегодня 20:00)` по Москве. Конец окна — последняя граница отчётных суток не позже момента запуска. Поэтому опоздавший запуск и повтор после сбоя берут то же окно.
- **Нахлёст 15 минут** нужен для транзакций, которые начались до 20:00, а закоммитились после снимка. У таких строк `updated_at` — время начала транзакции. Без нахлёста они не попали бы ни в одну выгрузку.
  - Строки из нахлёста приходят повторно.
  - Загрузчик аналитиков снимает повторы по `(id, updated_at)` и обновляет строку по `id`.
- **Промежуточные версии** строки за сутки не сохраняются: аналитикам нужно состояние перевозки. История её изменений — в таблице `shipment_events`.
- **Повтор за прошлое окно** (`EXPORT_DAYS_BACK` или `EXPORT_WINDOW_END`) выгружает строки, последнее изменение которых было в том окне. Строки, изменённые позже, уже есть в более поздних выгрузках.
- **Граница и расписание.** Граница окна задана в настройках задачи (`EXPORT_CUTOFF=20:00`), а не берётся из расписания. Эти два значения держим равными.

## Настройки CronJob и почему такие

| Поле | Значение | Зачем |
|---|---|---|
| `schedule`, `timeZone` | `0 20 * * *`, `Europe/Moscow` | 20:00 по Москве. Без `timeZone` расписание считалось бы в поясе kube-controller-manager — в MiniKube это UTC. |
| `concurrencyPolicy` | `Forbid` | Пока идёт плановая выгрузка, следующая плановая не стартует. У каждого запуска свои временные файлы (CSV и отметки), а готовые файлы подменяются атомарно. |
| `startingDeadlineSeconds` | `3600` | Если в 20:00 контроллер не смог запустить задачу (например, перезапускался кластер), запуск ещё допустим до 21:00. Окно от этого не меняется. |
| `restartPolicy` | `Never` | Урок 6 советует `OnFailure`. Здесь выбран `Never`: каждый повтор идёт новым подом, и лог упавшей попытки остаётся (сценарий 3). К тому же правило `OnExitCodes` в `podFailurePolicy` требует `restartPolicy: Never`. |
| `backoffLimit` | `3` | Ошибка выполнения (недоступна БД) — до трёх повторов, всего до четырёх попыток. Паузы Kubernetes — 10 с, 20 с, 40 с. |
| `podFailurePolicy` | код выхода 2 → `FailJob` | Ошибку настроек повтор не исправит, поэтому код 2 дают все ошибки, которые код проверяет до выгрузки: неразбираемые значения, неверные `EXPORT_TABLE` и `EXPORT_TS_COLUMN`, недоступный на запись `EXPORT_DIR`. Job завершается сразу и не тратит попытки (сценарий 5). |
| `activeDeadlineSeconds` | `1800` | Общий срок Job вместе с повторами — 30 минут. Зависшая выгрузка снимается и при `Forbid` не блокирует следующий день. |
| `successfulJobsHistoryLimit`, `failedJobsHistoryLimit` | `3`, `3` | История последних запусков с логами. В прогоне успешных Job стало четыре, и контроллер удалил самую старую (`Deleted job manual-run`). |
| `resources` | запрос 100m / 64Mi, лимит 1 CPU / 128Mi | Пик памяти процесса выгрузки в прогоне (`ru_maxrss`) — 41 МБ, от числа строк он не зависит. |
| `securityContext` | не root, `seccompProfile: RuntimeDefault`, файловая система образа только для чтения, без capabilities | Задаче нужно только читать БД и писать в `/exports`. |

## Как запустить

Нужны MiniKube, kubectl, Docker, bash и jq. Скрипт сценариев работает в Linux, macOS и Git Bash.

```bash
cd task-3/results
docker build -t shipments-export:1.0.0 exporter
minikube image load shipments-export:1.0.0            # для профиля не по умолчанию: minikube -p <профиль> image load …
kubectl apply -k k8s
kubectl -n logistics rollout status statefulset/analytics-db --timeout=300s   # ~1 мин: заливка данных
./run-scenarios.sh                                    # ~2 мин
```

- Выгрузка вне расписания: `kubectl -n logistics create job --from=cronjob/shipments-export manual-1`.
- Перевыпуск прошлых суток — та же Job с `EXPORT_DAYS_BACK=1` или `EXPORT_WINDOW_END=<конец окна>`, пример — сценарий 4.
- Удалить стенд: `kubectl delete namespace logistics`.

БД стенда заполняется при первом старте. Объёмы взяты из условия задания. Перевозки созданы равномерно за трое суток до заливки:

| Таблица | Строк |
|---|---|
| `shipments` | 360 000, по 120 000 в сутки по `created_at` |
| `shipment_events` | 900 000 |
| `clients` | 20 000 |
| `drivers` | 3 000 |
| `vehicles` | 1 500 |

По `updated_at` окна получаются разными: 120 704 и 82 841 строка. Изменения смещены к последним суткам.

## Сценарии

Прогон 03.12.2026, 11:14–11:16 по Москве. В сценариях с выгрузкой скрипт сверяет:
- число выгруженных строк с `count(*)` в БД за то же окно;
- число строк в CSV (заголовок плюс данные);
- поле `rows` в `_SUCCESS`.

| № | Сценарий | Что произошло |
|---|---|---|
| 1 | Ручной запуск Job из CronJob | Окно `[01.12.2026 19:45; 02.12.2026 20:00)`: 120 704 строки, 16,3 МБ, 0,48 с |
| 2 | Запуск по расписанию | Расписание временно поставлено на ближайшую минуту по Москве (`16 11 * * *`). CronJob сам создал Job `shipments-export-29938096` с плановым временем `11:16:00+03:00`. Окно то же, данные не менялись — sha256 файла совпал с ручным запуском. Затем расписание вернулось на `0 20 * * *`. |
| 3 | БД остановлена в момент запуска | Попытка 1 упала: `Connection refused`. Через 11 с Kubernetes создал второй под; БД к этому времени поднялась, попытка 2 прошла. Лог упавшей попытки читается и после завершения Job. |
| 4 | Перевыпуск прошлых суток | Job с `EXPORT_DAYS_BACK=1` выгрузила окно `[30.11.2026 19:45; 01.12.2026 20:00)` в `dt=2026-12-01`: 82 841 строка |
| 5 | Ошибка в настройках (`EXPORT_CUTOFF=25:99`) | Код выхода 2. Job `Failed` после одной попытки, причина `PodFailurePolicy`. `backoffLimit` не расходуется. |

Тот же код 2 и та же одна попытка будут при неверных `EXPORT_TABLE` и `EXPORT_TS_COLUMN` и при недоступном на запись `EXPORT_DIR`: код проверяет таблицу, колонку и каталог до выгрузки, поэтому повтор не может их исправить. В MiniKube этот путь отдельно не прогонялся; локально без кластера он проверен на PostgreSQL в Docker, вывод — [exporter/config-check.log](exporter/config-check.log).

У CronJob есть предупреждения `UnexpectedJob` на ручные Job из сценариев 1, 3, 4 и 5. Это штатно: `kubectl create job --from=cronjob/…` делает CronJob владельцем Job, которую контроллер не создавал.

## Оповещения

Правила Prometheus по метрикам kube-state-metrics — в [monitoring/shipments-export-alerts.yml](monitoring/shipments-export-alerts.yml):

| Правило | Когда срабатывает |
|---|---|
| `ShipmentsExportFailed` | Job выгрузки окончательно упала (условие `Failed`), в том числе ручная. Упавшая попытка, после которой повтор прошёл, тревогу не поднимает. |
| `ShipmentsExportLate` | Плановый запуск был, а успешного завершения после него нет. 45 минут считаем от времени по расписанию (`last_schedule_time`), а не через `for`: опоздавший запуск не сдвигает тревогу. Срабатывает и на самом первом запуске, когда успешных ещё не было |
| `ShipmentsExportMissing` | Больше 26 часов нет успешной выгрузки. Ловит и пропуск, при котором расписание не сработало вовсе. |
| `ShipmentsExportNeverSucceeded` | После установки за 26 часов ни одного успеха |

Правила проверены `promtool check rules`. Семь тестов `promtool test rules` на синтетических рядах метрик проверяют, что каждое правило срабатывает в своём случае и молчит, когда запуск прошёл; среди них — перенесённый из задания 2 случай «контроллер создал запуск с опозданием, запуск завис — тревога всё равно в своё время» и «первый запуск завис — тревога в 20:45». Вывод — [monitoring/promtool.log](monitoring/promtool.log). Prometheus в MiniKube не поднимался: живые оповещения не проверялись.

## Скриншоты

Это снимки вывода команд из прогона: сценарии — из [run-scenarios.log](run-scenarios.log), события — `kubectl get events` сразу после прогона.

| Файл | Что видно |
|---|---|
| [01-stand-minikube.png](screenshots/01-stand-minikube.png) | Стенд до сценариев: версия Kubernetes, контекст MiniKube, CronJob с расписанием и поясом, его настройки |
| [02-manual-run.png](screenshots/02-manual-run.png) | Ручной запуск: логи пода и сверка с БД |
| [03-scheduled-run.png](screenshots/03-scheduled-run.png) | Запуск по расписанию: Job создана контроллером CronJob, события `SuccessfulCreate`, `SawCompletedJob`, `SuccessfulDelete` |
| [04-retry-db-down.png](screenshots/04-retry-db-down.png) | Упавшая и успешная попытки одной Job, лог упавшей попытки |
| [05-backfill.png](screenshots/05-backfill.png) | Перевыпуск окна за 01.12.2026 |
| [06-bad-config.png](screenshots/06-bad-config.png) | Ошибка настроек: одна попытка, событие `PodFailurePolicy` |
| [07-cluster-summary.png](screenshots/07-cluster-summary.png) | Job и поды в истории, файлы в хранилище, `_SUCCESS`, начало CSV |
| [08-alert-rules-tests.png](screenshots/08-alert-rules-tests.png) | Проверка и тесты правил оповещений |

## Ограничения стенда

- **Хранилище.** Выгрузки в MiniKube лежат на томе PVC. В облаке на его месте бакет (GCS или S3), который читает загрузчик аналитиков. Запись в бакет в коде не реализована.
- **Одна таблица**, как требует задание. Для `shipment_events` подойдёт тот же образ с `EXPORT_TS_COLUMN=event_at`. Справочникам `drivers`, `vehicles`, `clients` нужен режим полной выгрузки: у них нет колонки времени изменения. Ни то, ни другое не проверялось.
- **Пароли** лежат в `Secret` манифеста — только для стенда. В облаке секрет приходит из хранилища секретов.
- **Время в CSV** — UTC со смещением: пояс сессии БД задан явно. Время в логах и в `_SUCCESS` — московское.
- **Не проверено сценариями:** поведение `Forbid`, `startingDeadlineSeconds` и `activeDeadlineSeconds`. Оно задано в манифесте и описано по документации Kubernetes.

Документация: [CronJob](https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/), [Job: повторы, backoffLimit, podFailurePolicy](https://kubernetes.io/docs/concepts/workloads/controllers/job/), [метрики kube-state-metrics для CronJob](https://github.com/kubernetes/kube-state-metrics/blob/main/docs/metrics/workload/cronjob-metrics.md) и [для Job](https://github.com/kubernetes/kube-state-metrics/blob/main/docs/metrics/workload/job-metrics.md).
