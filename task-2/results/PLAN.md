# План конфигурации и внедрения: прайс-листы для B2B-клиентов

Решение — [ADR-002](ADR-002-price-list-export.md): Kubernetes CronJob с генератором на Python. Ниже — шаги от уточнения требований до эксплуатации. У каждого шага есть условие «Готово, когда».

Проверки, которые уже можно было сделать без магазина, лежат в [checks/](checks/): запрос на синтетических данных, правила оповещений с тестами и проверка манифеста API-сервером Kubernetes. Скрипт — [run-checks.sh](checks/run-checks.sh), вывод — [run-checks.log](checks/run-checks.log).

## 1. Уточнить требования

- Подтвердить допущения Д1–Д6 из ADR:
  - что входит в прайс-лист;
  - файл на клиента или общий;
  - «в 6:00» — это старт или готовность файлов;
  - формат по клиентам;
  - есть ли в кластере мониторинг;
  - нагрузка на БД в 6:00.
- Срок хранения файлов: предлагаем 30 дней.
- Как B2B-кабинет показывает файл: ссылка на скачивание, время жизни ссылки.

**Готово, когда** ответы записаны в ADR, а расписание и формат файла согласованы с отделом продаж.

## 2. Запрос и доступ к данным

Запрос на одного клиента. Имена колонок условные, сверить со схемой магазина.

```sql
SELECT p.sku,
       p.name                            AS product_name,
       c.name                            AS category,
       coalesce(cp.price, p.base_price)  AS price,
       cp.price IS NOT NULL              AS has_client_price
FROM products p
JOIN categories c ON c.id = p.category_id
LEFT JOIN client_prices cp ON cp.product_id = p.id AND cp.client_id = %(client_id)s
WHERE p.is_active
ORDER BY c.name, p.name;
```

- `JOIN categories` — внутреннее соединение: товар без категории в прайс-лист не попадёт. Если в магазине `category_id` бывает пустым, нужен `LEFT JOIN` и подпись «без категории».
- Индекс `client_prices (client_id, product_id)`, если его ещё нет. Обычно это первичный ключ.
- Роль БД `price_list_reader`: `SELECT` на четыре таблицы, `default_transaction_read_only = on`. Если у БД есть реплика для чтения, подключаться к ней.

Проверка на синтетических данных по верхним границам задания ([schema-seed.sql](checks/schema-seed.sql), [gen_check.py](checks/gen_check.py)):
- данные: 10 000 товаров, из них 9 800 активных, 200 категорий, 500 клиентов, 20 000 цен клиентов;
- запрос на клиента — 13 мс: цены клиента ищутся по первичному ключу `client_prices`, все данные — в кэше БД;
- все 500 прайс-листов — 4,9 млн строк, 295 МБ CSV — за 11 с одним процессом;
- пик памяти процесса — 38 МБ.

XLSX этой проверкой не покрыт. Как запрос ведёт себя на данных магазина, проверяет шаг 7.

**Готово, когда** запрос сверен со схемой магазина, роль создана, а `EXPLAIN ANALYZE` на копии данных показывает поиск по индексу.

## 3. Генератор

Python 3.12, psycopg 3, openpyxl (режим `write_only`), клиент хранилища: `google-cloud-storage` или `boto3`.

1. Дата прайс-листа — сегодня по Москве.
2. Для каждого клиента:
   - выполнить запрос;
   - записать строки потоком во временный файл: CSV — `COPY … TO STDOUT`, XLSX — `write_only`;
   - загрузить файл в `price-lists/<дата>/<клиент>.<csv|xlsx>`.
3. Записать `_SUCCESS`: дата, число клиентов и строк, время окончания.
4. Логи — по строке JSON на событие: начало, клиент готов, итог, ошибка.
5. Код выхода:
   - 0 — успех;
   - 1 — ошибка, после которой есть смысл повторить: БД или хранилище недоступны;
   - 2 — ошибка настройки: повтор её не исправит.

Повтор за тот же день перезаписывает файлы по одному, поэтому во время перевыпуска кабинет может показывать смесь утренних и новых файлов. Объект в хранилище заменяется целиком, так что недописанный файл кабинет не видит. `_SUCCESS` в начале запуска не удаляется: если повтор упадёт, кабинет продолжит показывать уже опубликованные файлы, но готовым останется смешанный набор. Если смесь недопустима — писать в новый префикс даты и переключать `_SUCCESS` атомарно, как в задании 3.

Прайс-лист за прошлую дату генератор не выпускает. В БД только текущие цены, и файл за прошлую дату из них был бы неверным. Если такой перевыпуск понадобится, сначала нужна история цен: период действия у цены клиента.

**Готово, когда** юнит-тесты на запрос и формат проходят, а локальный прогон по копии схемы даёт по файлу на клиента. Число строк в каждом файле должно совпасть с `count(*)` по тому же запросу.

## 4. Образ

- `python:3.12-slim`, пользователь не root, зависимости зафиксированы.
- Временные файлы — в `emptyDir` `/tmp`, корневая файловая система только для чтения.
- Тег неизменяемый, например `1.0.0` или хеш коммита. Сканирование образа — в CI.

**Готово, когда** образ собран в CI, сканер не нашёл критичных уязвимостей, а `docker run` с `--read-only --user 10001` проходит локальный прогон шага 3.

## 5. Хранилище и права

- Бакет `price-lists`: приватный, префикс на дату, правило жизненного цикла — удалять объекты старше 30 дней.
- Доступ задачи без ключей: сервисный аккаунт Kubernetes `price-list-export` связан с облачной ролью «запись в `price-lists/`». В GKE это Workload Identity, в EKS — IRSA или Pod Identity.
- B2B-кабинет получает право читать `price-lists/` и подписывать ссылки на файлы.
- Пароль БД — в Secret Manager или Secrets Manager. В кластер он попадает через External Secrets.
- NetworkPolicy: исходящие соединения только к БД и API хранилища.

**Готово, когда** под с сервисным аккаунтом `price-list-export` записывает тестовый объект в `price-lists/`, но не может записать в другой бакет и не открывает соединения, кроме БД и хранилища.

## 6. CronJob

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: price-list-export
  namespace: pricing
spec:
  schedule: "0 6 * * *"
  timeZone: Europe/Moscow
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: 1800      # опоздавший запуск допустим до 6:30
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      backoffLimit: 2                # всего до трёх попыток
      activeDeadlineSeconds: 900     # зависший запуск снимается через 15 мин
      podFailurePolicy:
        rules:
          - action: FailJob          # ошибка настройки (код 2) — без повторов
            onExitCodes: {containerName: export, operator: In, values: [2]}
      template:
        spec:
          serviceAccountName: price-list-export
          restartPolicy: Never
          securityContext:
            runAsNonRoot: true
            runAsUser: 10001
            seccompProfile: {type: RuntimeDefault}
          containers:
            - name: export
              image: registry.example.com/shop/price-list-export:1.0.0
              envFrom:
                - configMapRef: {name: price-list-export-config}  # хост БД, бакет, пояс
                - secretRef: {name: price-list-export-db}         # из External Secrets
              resources:
                requests: {cpu: 200m, memory: 128Mi}
                limits: {cpu: "1", memory: 256Mi}
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities: {drop: [ALL]}
              volumeMounts: [{name: tmp, mountPath: /tmp}]
          volumes:
            - name: tmp
              emptyDir: {sizeLimit: 1Gi}
```

- `restartPolicy: Never`: каждая попытка идёт в новом поде, и лог упавшей попытки остаётся. При `OnFailure` контейнер перезапускается в том же поде, и лог прошлой попытки теряется.
- `activeDeadlineSeconds` считается на всю Job, вместе с повторами.
- Лимиты взяты с запасом от замера шага 2 (38 МБ, 11 с) и уточняются в шаге 7.

Манифест принят API-сервером Kubernetes 1.37 (`kubectl apply --dry-run=server`, вывод — в [run-checks.log](checks/run-checks.log)). Так проверены схема и допустимые значения полей, но не поведение по расписанию: его проверяет шаг 7.

**Готово, когда** манифест лежит в репозитории развёртывания и проходит `--dry-run=server` на тестовом кластере.

## 7. Проверка на тестовом стенде

| Проверка | Ожидаемый результат |
|---|---|
| `kubectl -n pricing create job --from=cronjob/price-list-export check-1` | По файлу на клиента, `_SUCCESS` с числом строк, равным сумме `count(*)` по клиентам |
| Повторный запуск в тот же день | Те же объекты перезаписаны, дублей нет |
| Временное расписание на ближайшую минуту | Job создана контроллером CronJob в заданное московское время |
| БД недоступна в момент запуска | Попытка падает, новый под повторяет, после восстановления БД — успех |
| Неверная настройка, код выхода 2 | Job `Failed` после первой попытки, причина `PodFailurePolicy` |
| Нет прав на бакет | Job `Failed` после трёх попыток, приходит оповещение |
| Объём как в проде | Время и пик памяти; по ним уточнить `resources` и `activeDeadlineSeconds` |

**Готово, когда** все строки таблицы прошли, а время и память записаны в ADR.

## 8. Мониторинг и оповещения

Правила Prometheus по метрикам kube-state-metrics:

```yaml
groups:
  - name: price-list-export
    rules:
      - alert: PriceListExportFailed
        # Job из этого CronJob окончательно упала (условие Failed), включая ручной запуск.
        # Попытка, после которой повтор прошёл, тревогу не поднимает.
        expr: |
          kube_job_failed{namespace="pricing", condition="true"} == 1
          and on (namespace, job_name)
          kube_job_owner{namespace="pricing", owner_kind="CronJob", owner_name="price-list-export"}
        labels: {severity: page}
        annotations:
          summary: "Генерация прайс-листов {{ $labels.job_name }} упала после всех попыток"

      - alert: PriceListExportLate
        # Запуск в 6:00 создан (пусть и с опозданием), но к 6:30 успешно не завершился.
        # Считаем от времени по расписанию, а не через for: опоздавший запуск не сдвигает тревогу.
        # До первого успеха ряда last_successful_time нет — тогда сравниваем с моментом перед запуском.
        expr: |
          (
            kube_cronjob_status_last_schedule_time{namespace="pricing", cronjob="price-list-export"}
            >
            (
              kube_cronjob_status_last_successful_time{namespace="pricing", cronjob="price-list-export"}
              or on (namespace, cronjob)
              (kube_cronjob_status_last_schedule_time{namespace="pricing", cronjob="price-list-export"} - 1)
            )
          )
          and
          (
            time() - kube_cronjob_status_last_schedule_time{namespace="pricing", cronjob="price-list-export"}
            > 30 * 60
          )
        labels: {severity: page}
        annotations:
          summary: "Прайс-листы не готовы через 30 минут после запуска по расписанию"

      - alert: PriceListExportNotStarted
        # Сегодняшний запуск к 6:30 не создан: последний плановый был больше 24 ч 30 мин назад.
        expr: |
          time() - kube_cronjob_status_last_schedule_time{namespace="pricing", cronjob="price-list-export"}
          > 24 * 3600 + 30 * 60
        labels: {severity: page}
        annotations:
          summary: "Запуск генерации прайс-листов в 6:00 не состоялся"

      - alert: PriceListExportNeverSucceeded
        # После установки CronJob за 26 часов не было ни одного успешного запуска.
        expr: absent(kube_cronjob_status_last_successful_time{namespace="pricing", cronjob="price-list-export"})
        for: 26h
        labels: {severity: page}
        annotations:
          summary: "У генерации прайс-листов нет ни одного успешного запуска"
```

Что ловит каждое правило:
- `PriceListExportFailed` — Job упала после всех попыток, сразу. Счётчик упавших подов для этого не годится: он поднял бы тревогу и тогда, когда вторая попытка прошла. Тревога держится, пока упавшая Job лежит в истории, после разбора её удаляют.
- `PriceListExportLate` и `PriceListExportNotStarted` вместе дают тревогу в 6:30, если прайс-листов нет: первое — когда запуск был, но не завершился успешно, второе — когда контроллер CronJob его не создал. Оба считают от времени по расписанию, поэтому ручной перевыпуск накануне их не сдвигает. `PriceListExportLate` срабатывает и на самом первом запуске, когда успешных ещё не было.
- `PriceListExportNeverSucceeded` — после установки CronJob за 26 часов не было ни одного успешного запуска.

Правила проверены `promtool check rules` и `promtool test rules`: семь сценариев в [alerts.test.yml](checks/alerts.test.yml), включая «запуск прошёл в 6:01 — тревоги нет», «контроллер создал запуск в 6:20, он завис — тревога всё равно в 6:30» и «первый запуск завис — тревога в 6:30». Срабатывание на живом кластере проверяет шаг 7.

Ещё:
- Grafana: время последнего успеха, длительность запусков, упавшие Job.
- Логи генератора из stdout собирает сборщик логов кластера. В них JSON-события с числом клиентов и строк.

**Готово, когда** правила загружены в Prometheus, а проверка «нет прав на бакет» из шага 7 привела к оповещению в канал дежурных.

## 9. Выкатка

1. Образ и манифесты — через тот же CI/CD, что у сервисов магазина: Helm, Kustomize или GitOps.
2. Тестовый стенд → шаг 7 → прод.
3. Первый запуск в проде — вручную днём (`create job --from`), сверка файлов с отделом продаж. Затем включить расписание.

**Готово, когда** первый плановый запуск в 6:00 прошёл без ручных действий, а кабинет показал клиентам файлы за дату.

## 10. Эксплуатация

- Перевыпуск за сегодня, например после исправления цен: `kubectl -n pricing create job --from=cronjob/price-list-export price-list-reissue-1`.
- Приостановить: `kubectl -n pricing patch cronjob price-list-export -p '{"spec":{"suspend":true}}'`. На время паузы `PriceListExportNotStarted` сработает — заглушить его в Alertmanager.
- Сменить время: поле `schedule`. Пояс не трогать.
- Условия пересмотра решения — в [ADR-002](ADR-002-price-list-export.md#недостатки-ограничения-риски): появилась логика обработки или зависимости шагов, объём вырос на порядки.

**Готово, когда** эти команды и разбор тревог записаны в инструкцию дежурного.
