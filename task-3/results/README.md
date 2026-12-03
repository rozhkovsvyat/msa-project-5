# Задание 3. Distributed Scheduling с Kubernetes CronJob

Ежедневно в 20:00 по Москве CronJob `shipments-export` запускает Job. Под Job выгружает таблицу `shipments` из БД аналитика по перевозкам в CSV и кладёт файл в хранилище выгрузок.

Всё проверено в MiniKube (Kubernetes 1.37, профиль `msa5`). Прогон 03.12.2026 на чистом стенде — все проверки `OK`, полный вывод в [run-scenarios.log](run-scenarios.log).

| Что | Где |
|---|---|
| Образ задачи выгрузки | [exporter/Dockerfile](exporter/Dockerfile), код — [exporter/export_table.py](exporter/export_table.py) |
| CronJob | [k8s/30-shipments-export-cronjob.yaml](k8s/30-shipments-export-cronjob.yaml) |
| Настройки задачи и хранилище выгрузок | [k8s/20-shipments-export-config.yaml](k8s/20-shipments-export-config.yaml) |
| БД аналитика для стенда | [k8s/10-analytics-db.yaml](k8s/10-analytics-db.yaml), схема и данные — [k8s/analytics-db-init/](k8s/analytics-db-init/) |
| Применение всего разом | [k8s/kustomization.yaml](k8s/kustomization.yaml) |
| Сценарии и их проверка | [run-scenarios.sh](run-scenarios.sh), вывод — [run-scenarios.log](run-scenarios.log) |
| Демонстрация | [screenshots/](screenshots/) |

## Как работает

1. В 20:00 по Москве контроллер CronJob создаёт Job `shipments-export-<время>`, Job создаёт под.
2. Под подключается к БД учёткой `analytics_export`: у неё есть только право чтения.
3. Под выгружает перевозки, изменённые за отчётные сутки.
   - Окно выгрузки — полуинтервал `[вчера 20:00; сегодня 20:00)` по колонке `updated_at`.
   - Поэтому каждая версия строки попадает ровно в одну ежедневную выгрузку.
   - Опоздавший запуск, повтор после сбоя и ручной перезапуск берут то же окно.
4. Строки идут потоком: `COPY (SELECT …) TO STDOUT` пишется в файл блоками. Память не зависит от числа строк.
5. Результат — `/exports/shipments/dt=<дата>/shipments.csv` и рядом `_SUCCESS`.
   - `_SUCCESS` содержит окно, число строк, размер и sha256.
   - Файл пишется во временный и затем переименовывается.
   - Загрузчик аналитиков берёт папку, только когда в ней есть `_SUCCESS`.
6. Под завершается с кодом 0 или 1. Kubernetes отмечает Job как `Complete` или `Failed` и хранит последние запуски вместе с логами.

Логи — JSON-строки (`export_started`, `export_finished`, `export_failed`), их можно собирать в любую систему логов без разбора текста.

## Настройки CronJob и почему такие

| Поле | Значение | Зачем |
|---|---|---|
| `schedule`, `timeZone` | `0 20 * * *`, `Europe/Moscow` | 20:00 по Москве, а не по часам узла. Узел MiniKube живёт в UTC. |
| `concurrencyPolicy` | `Forbid` | Пока идёт выгрузка, следующая не стартует, и два пода не пишут один файл. |
| `startingDeadlineSeconds` | `3600` | Если в 20:00 контроллер не смог запустить задачу (рестарт кластера), запуск ещё допустим до 21:00. Окно от этого не меняется. |
| `backoffLimit` | `3` | До трёх повторов при ошибке; Kubernetes делает паузы 10 с, 20 с, 40 с. |
| `restartPolicy` | `Never` | Каждый повтор — новый под, лог упавшей попытки остаётся для разбора (сценарий 3). |
| `activeDeadlineSeconds` | `1800` | Зависшая выгрузка снимается через 30 мин. Иначе при `Forbid` она заблокировала бы и запуск следующего дня. |
| `successfulJobsHistoryLimit`, `failedJobsHistoryLimit` | `3`, `3` | История последних запусков с логами. В прогоне успешных Job стало четыре, и контроллер удалил самую старую (`Deleted job manual-run`). |
| `resources` | запрос 100m / 64Mi, лимит 1 CPU / 128Mi | Пиковая память пода в прогоне — 41 МБ, от числа строк не зависит. |
| `securityContext` | не root, файловая система образа только для чтения, без capabilities | Задаче нужно только читать БД и писать в `/exports`. |

`EXPORT_CUTOFF=20:00` в настройках задачи совпадает с расписанием: граница окна — время, на которое назначен запуск.

## Как запустить

Нужны MiniKube, kubectl, Docker, bash и jq.

```bash
cd task-3/results
docker build -t shipments-export:1.0.0 exporter
minikube image load shipments-export:1.0.0
kubectl apply -k k8s
kubectl -n logistics rollout status statefulset/analytics-db --timeout=300s   # ~1 мин: заливка данных
./run-scenarios.sh                                                           # ~2 мин
```

- Выгрузка вне расписания: `kubectl -n logistics create job --from=cronjob/shipments-export manual-1`.
- Догрузка пропущенных суток — та же Job с переменной `EXPORT_WINDOW_END`, пример в сценарии 4.
- Удалить стенд: `kubectl delete namespace logistics`.

БД стенда заполняется при первом старте. Объёмы — из условия задания, перевозки — за трое суток до момента заливки:

| Таблица | Строк |
|---|---|
| `shipments` | 360 000, около 120 000 за сутки |
| `shipment_events` | 900 000 |
| `clients` | 20 000 |
| `drivers` | 3 000 |
| `vehicles` | 1 500 |

## Сценарии

Прогон 03.12.2026, 10:42–10:44 по Москве. В каждом сценарии скрипт сверяет:
- число выгруженных строк с `count(*)` в БД за то же окно;
- число строк в CSV (заголовок плюс данные);
- значение `rows` в `_SUCCESS`.

| № | Сценарий | Что произошло |
|---|---|---|
| 1 | Ручной запуск Job из CronJob | Окно `[01.12 20:00; 02.12 20:00)`: 119 470 строк, 16,1 МБ, 0,37 с, пик памяти 41 МБ. |
| 2 | Запуск по расписанию | Расписание временно поставлено на ближайшую минуту по Москве (`44 10 * * *`). CronJob сам создал Job `shipments-export-29938064`, плановое время `10:44:00+03:00`. То же окно, sha256 файла совпал с ручным запуском — повтор ничего не задвоил. Расписание вернулось на `0 20 * * *`. |
| 3 | БД остановлена в момент запуска | Попытка 1 упала: `Connection refused`. Через 11 с Kubernetes создал второй под; к этому времени БД поднялась, попытка 2 прошла. Под упавшей попытки остался с логом. |
| 4 | Догрузка пропущенных суток | Job с `EXPORT_WINDOW_END=2026-12-01T20:00+03:00` выгрузила окно `[30.11 20:00; 01.12 20:00)` в `dt=2026-12-01`: 84 337 строк. |

Предупреждения `UnexpectedJob` у CronJob на ручных Job из сценариев 1, 3 и 4 — штатные. `kubectl create job --from=cronjob/…` делает CronJob владельцем Job, которую контроллер не создавал.

## Скриншоты

| Файл | Что видно |
|---|---|
| [01-stand-minikube.png](screenshots/01-stand-minikube.png) | MiniKube запущен, образ загружен, CronJob с расписанием и поясом, настройки из `describe` |
| [02-manual-run.png](screenshots/02-manual-run.png) | Ручной запуск: логи пода и сверка с БД |
| [03-scheduled-run.png](screenshots/03-scheduled-run.png) | Запуск по расписанию: Job создана контроллером CronJob, события `SuccessfulCreate` и `SawCompletedJob` |
| [04-retry-db-down.png](screenshots/04-retry-db-down.png) | Упавшая и успешная попытки одной Job, события пересоздания пода |
| [05-backfill.png](screenshots/05-backfill.png) | Догрузка окна за 01.12 |
| [06-cluster-summary.png](screenshots/06-cluster-summary.png) | Job и поды в истории, файлы в хранилище, `_SUCCESS`, начало CSV |

## Ограничения стенда

- Хранилище выгрузок в MiniKube — том PVC. В облаке на его месте бакет (GCS или S3), который читает загрузчик аналитиков. Запись в бакет в коде не реализована и не проверялась.
- Выгружается одна таблица, как требует задание. Остальные четыре — тем же образом с другими `EXPORT_TABLE` и `EXPORT_TS_COLUMN`: по CronJob на таблицу или список таблиц в одной задаче. Не проверялось.
- Пароли лежат в `Secret` манифеста — только для стенда. В облаке секрет приходит из хранилища секретов.
- Время в CSV — в UTC со смещением (`+00`), как хранит PostgreSQL. Время в логах и в `_SUCCESS` — московское.
- Повтор при сбое проверен сценарием 3. Поведение `Forbid`, `startingDeadlineSeconds` и `activeDeadlineSeconds` задано в манифесте и описано по документации Kubernetes; отдельными сценариями не проверялось.

Документация: [CronJob](https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/), [Job: повторы и backoffLimit](https://kubernetes.io/docs/concepts/workloads/controllers/job/#pod-backoff-failure-policy).
