# План конфигурации и внедрения: прайс-листы для B2B-клиентов

Решение — [ADR-002](ADR-002-price-list-export.md): Kubernetes CronJob с генератором на Python. Ниже — шаги от уточнения требований до эксплуатации. В каждом шаге: что делаем и как проверяем.

## 1. Уточнить требования

- Подтвердить допущения Д1–Д4 из ADR:
  - что входит в прайс-лист;
  - файл на клиента или общий;
  - «в 6:00» — это старт или готовность файлов;
  - формат по клиентам.
- Срок хранения файлов: предлагаем 30 дней.
- Кто и как забирает файлы: ссылка в B2B-кабинете, письмо.

**Готово, когда** ответы записаны в ADR, а расписание и формат файла согласованы с отделом продаж.

## 2. Запрос и доступ к данным

Запрос на одного клиента. Имена колонок условные, сверить со схемой магазина.

```sql
SELECT p.sku,
       p.name                            AS product_name,
       c.name                            AS category,
       coalesce(cp.price, p.base_price)  AS price,
       cp.price IS NOT NULL              AS client_price
FROM products p
JOIN categories c ON c.id = p.category_id
LEFT JOIN client_prices cp ON cp.product_id = p.id AND cp.client_id = %(client_id)s
WHERE p.is_active
ORDER BY c.name, p.name;
```

- **Индекс** `client_prices (client_id, product_id)`, если его ещё нет. Обычно это первичный ключ.
- **Роль БД** `price_list_reader`: `SELECT` на четыре таблицы, `default_transaction_read_only = on`. Если у БД есть реплика для чтения, подключаться к ней.

**Проверено на синтетических данных** по верхним границам задания (03.12.2026, PostgreSQL 16):
- данные: 10 000 товаров, 200 категорий, 500 клиентов, 20 952 цены клиентов;
- запрос на клиента — 14 мс: индекс по первичному ключу `client_prices`, остальное — в памяти;
- все 500 прайс-листов — 4,9 млн строк, 295 МБ CSV — за 11,2 с одним процессом;
- пик памяти процесса — 39 МБ.

XLSX этой проверкой не покрыт.

## 3. Генератор

Python 3.12, psycopg 3, openpyxl (режим `write_only`), клиент хранилища: `google-cloud-storage` или `boto3`.

1. Определить дату прайс-листа. По умолчанию — сегодня по Москве; для перевыпуска — переменная `PRICE_DATE`.
2. Удалить `_SUCCESS` за дату, если он есть, чтобы читатели не брали незаконченный набор.
3. Для каждого клиента:
   - выполнить запрос;
   - записать строки потоком во временный файл: CSV — `COPY … TO STDOUT`, XLSX — `write_only`;
   - загрузить файл в `price-lists/<дата>/<клиент>.<csv|xlsx>`.
   Повтор за ту же дату перезаписывает те же объекты.
4. Записать `_SUCCESS`: дата, число клиентов и строк, время.
5. Логи — по строке JSON на событие: начало, клиент готов, итог, ошибка. Код выхода: 0 — успех, 1 — ошибка, после неё Kubernetes делает повтор.

**Готово, когда** юнит-тесты на запрос и формат проходят, а локальный прогон по копии схемы даёт по файлу на клиента. Число строк в каждом файле должно совпасть с `count(*)` по тому же запросу.

## 4. Образ

- `python:3.12-slim`, пользователь не root, зависимости зафиксированы.
- Временные файлы — в `emptyDir` `/tmp`, корневая файловая система только для чтения.
- Тег неизменяемый, например `1.0.0` или хеш коммита. Сканирование образа — в CI.

## 5. Хранилище и права

- **Бакет** `price-lists`: приватный, префикс на дату, правило жизненного цикла — удалять объекты старше 30 дней.
- **Доступ задачи без ключей:** сервисный аккаунт Kubernetes `price-list-export` связан с облачной ролью «запись в `price-lists/`». В GKE это Workload Identity, в EKS — IRSA или Pod Identity.
- **Пароль БД** — в Secret Manager или Secrets Manager. В кластер он попадает через External Secrets.
- **NetworkPolicy:** исходящие соединения только к БД и API хранилища.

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
      backoffLimit: 2
      activeDeadlineSeconds: 900     # зависший запуск снимается через 15 мин
      template:
        spec:
          serviceAccountName: price-list-export
          restartPolicy: Never
          securityContext: {runAsNonRoot: true, runAsUser: 10001}
          containers:
            - name: export
              image: registry.example.com/shop/price-list-export:1.0.0
              envFrom:
                - configMapRef: {name: price-list-export-config}  # хост БД, бакет, пояс
                - secretRef: {name: price-list-export-db}         # из External Secrets
              resources:
                requests: {cpu: 200m, memory: 128Mi}
                limits: {cpu: "1", memory: 256Mi}
              securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true}
              volumeMounts: [{name: tmp, mountPath: /tmp}]
          volumes:
            - name: tmp
              emptyDir: {sizeLimit: 1Gi}
```

Манифест прошёл проверку API-сервером Kubernetes 1.37: `kubectl apply --dry-run=server`. Лимиты взяты с запасом от замера шага 2 (39 МБ, 11 с) и уточняются в шаге 7. Тот же набор настроек проверен прогоном в [задании 3](../../task-3/results/README.md).

## 7. Проверка на тестовом стенде

| Проверка | Ожидаемый результат |
|---|---|
| `kubectl create job --from=cronjob/price-list-export check-1` | По файлу на клиента, `_SUCCESS` с числом строк, равным сумме `count(*)` по клиентам |
| Повторный запуск за ту же дату | Те же объекты перезаписаны, дублей нет |
| Временное расписание на ближайшую минуту | Job создана контроллером CronJob в заданное московское время |
| БД недоступна в момент запуска | Попытка падает, новый под повторяет, после восстановления БД — успех |
| Нет прав на бакет | Job `Failed` после двух повторов, приходит оповещение |
| Объём как в проде | Время и пик памяти; по ним уточнить `resources` и `activeDeadlineSeconds` |

## 8. Мониторинг и оповещения

Метрики kube-state-metrics в Prometheus:

```yaml
groups:
  - name: price-list-export
    rules:
      - alert: PriceListExportFailed
        # Job окончательно упала (условие Failed), а не просто одна из попыток
        expr: kube_job_failed{namespace="pricing", job_name=~"price-list-export-.*", condition="true"} == 1
        labels: {severity: page}
        annotations:
          summary: "Генерация прайс-листов упала после повторов"
      - alert: PriceListExportMissing
        # успешный запуск старше 24 ч 30 мин: сегодняшний к 6:30 не прошёл
        expr: time() - kube_cronjob_status_last_successful_time{namespace="pricing", cronjob="price-list-export"} > 88200
        labels: {severity: page}
        annotations:
          summary: "К 6:30 нет готовых прайс-листов"
```

Правила проверены `promtool check rules`: синтаксис и выражения корректны. Срабатывание на живом кластере проверяет шаг 7.

- Первое правило смотрит на условие `Failed` у Job, а не на счётчик упавших подов. Иначе запуск, который прошёл со второй попытки, тоже поднимал бы тревогу.
- Оповещение держится, пока упавшая Job лежит в истории. После разбора её удаляют.

- Grafana: время последнего успеха, длительность запусков, упавшие Job.
- Логи генератора из stdout собирает сборщик логов кластера. В них JSON-события с числом клиентов и строк.

## 9. Выкатка

1. Образ и манифесты — через тот же CI/CD, что у сервисов магазина: Helm, Kustomize или GitOps.
2. Тестовый стенд → шаг 7 → прод.
3. Первый запуск в проде — вручную днём (`create job --from`), сверка файлов с отделом продаж. Затем включить расписание.

## 10. Эксплуатация

- **Перевыпуск за дату:** Job из CronJob с `PRICE_DATE=<дата>`.
- **Приостановить:** `kubectl patch cronjob price-list-export -p '{"spec":{"suspend":true}}'`.
- **Сменить время:** поле `schedule`. Пояс не трогать.
- **Условия пересмотра решения** — в [ADR-002](ADR-002-price-list-export.md#последствия): появилась логика обработки или зависимости шагов, объём вырос на порядки.
