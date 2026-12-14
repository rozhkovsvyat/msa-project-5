#!/usr/bin/env bash
# Сценарии POC задания 1 на поднятом стенде (docker compose up -d; docker compose run --rm delivery-files).
#   ./run-scenarios.sh            — все сценарии по порядку
#   ./run-scenarios.sh 2          — один сценарий
# Нужны bash, curl, jq, docker. Выкладку файла и событие «файл загружен» делает скрипт
# за службу доставки: копирует файл из data/outbox в data/incoming и отправляет событие
# Asset delivery_statuses через REST API Airflow с датой отчёта в extra.
set -euo pipefail
cd "$(dirname "$0")"

API=http://localhost:8080
MAIL=http://localhost:8025
DAG=marketing_customer_report

token() {
  curl -fsS -X POST "$API/auth/token" -H 'Content-Type: application/json' \
    -d '{"username":"airflow","password":"airflow"}' | jq -r .access_token
}
TOKEN=$(token)
api() { curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' "$@"; }
enc() { jq -rn --arg v "$1" '$v|@uri'; }

latest_run() {
  api "$API/api/v2/dags/$DAG/dagRuns?order_by=-run_after&limit=1" | jq -r '.dag_runs[0].dag_run_id // ""'
}

# Служба доставки выложила файл за день и сообщила об этом событием.
upload_and_notify() {
  local day=$1
  mkdir -p data/incoming
  cp "data/outbox/deliveries_$day.csv" "data/incoming/deliveries_$day.csv"
  local asset_id
  asset_id=$(api "$API/api/v2/assets?name_pattern=delivery_statuses" | jq -r '.assets[0].id')
  api -X POST "$API/api/v2/assets/events" \
    -d "{\"asset_id\": $asset_id, \"extra\": {\"report_date\": \"$day\"}}" >/dev/null
  echo "  файл deliveries_$day.csv выложен, событие отправлено"
}

wait_new_run() {
  local before=$1 run
  for _ in $(seq 60); do
    run=$(latest_run)
    if [[ -n "$run" && "$run" != "$before" ]]; then echo "$run"; return; fi
    sleep 2
  done
  echo "запуск не появился" >&2; exit 1
}

task_state() {
  api "$API/api/v2/dags/$DAG/dagRuns/$(enc "$1")/taskInstances/$2" | jq -r '.state // "none"'
}

wait_run() {
  local run=$1 state
  for _ in $(seq 180); do
    state=$(api "$API/api/v2/dags/$DAG/dagRuns/$(enc "$run")" | jq -r .state)
    [[ "$state" == success || "$state" == failed ]] && { echo "$state"; return; }
    sleep 3
  done
  echo "timeout"
}

show_run() {
  local run=$1
  api "$API/api/v2/dags/$DAG/dagRuns/$(enc "$run")" \
    | jq -r '"  запуск \(.dag_run_id): \(.state), \(.start_date) → \(.end_date)"'
  api "$API/api/v2/dags/$DAG/dagRuns/$(enc "$run")/taskInstances" \
    | jq -r '.task_instances | sort_by(.start_date // "z") | .[] | "    \(.task_id): \(.state), попыток \(.try_number), \(.duration // 0 | floor) с"'
}

xcom() {
  api "$API/api/v2/dags/$DAG/dagRuns/$(enc "$1")/taskInstances/$2/xcomEntries/return_value" | jq -c .value
}

expect() {
  if [[ "$1" == "$2" ]]; then echo "  OK: $3"; else echo "  FAIL: $3 (ожидалось $2, получено $1)"; FAILED=1; fi
}

mails() {
  curl -fsS "$MAIL/api/v1/messages" | jq -r '.messages[] | "    письмо: \(.Subject)"'
}
mail_count() { curl -fsS "$MAIL/api/v1/messages" | jq -r '.messages_count // .total'; }
last_subject() { curl -fsS "$MAIL/api/v1/messages" | jq -r '.messages[0].Subject'; }
# Письмо отправляет колбэк DAG после завершения запуска — ждём его до 30 с.
expect_mail() {
  local before=$1 subject=$2
  for _ in $(seq 15); do [[ "$(mail_count)" -gt "$before" ]] && break; sleep 2; done
  expect "$(mail_count)" "$((before + 1))" "пришло одно письмо"
  expect "$(last_subject)" "$subject" "тема письма"
}

FAILED=0
# Если скрипт оборвётся посреди сценария 3, база-источник не останется остановленной.
trap 'docker compose start marketing-db >/dev/null 2>&1 || true' EXIT

scenario_1() {
  echo "1. Обычный день 2026-12-01: 3 % недоставленных — ветка без инцидентов, письмо об успехе"
  local before mails_before run
  before=$(latest_run); mails_before=$(mail_count)
  upload_and_notify 2026-12-01
  run=$(wait_new_run "$before")
  expect "$(wait_run "$run")" success "пайплайн завершён успешно"
  show_run "$run"
  echo "  метрики: $(xcom "$run" build_customer_report)"
  expect "$(task_state "$run" no_incidents)" success "ветка no_incidents выбрана"
  expect "$(task_state "$run" register_delivery_incidents)" skipped "ветка инцидентов пропущена"
  echo "  выгрузка: $(xcom "$run" export_report)"
  expect_mail "$mails_before" "[Airflow] $DAG: отчёт за 2026-12-01 готов"
}

scenario_2() {
  echo "2. Проблемный день 2026-12-02: 9 % недоставленных — ветка инцидентов, письмо об успехе"
  local before mails_before run
  before=$(latest_run); mails_before=$(mail_count)
  upload_and_notify 2026-12-02
  run=$(wait_new_run "$before")
  expect "$(wait_run "$run")" success "пайплайн завершён успешно"
  show_run "$run"
  echo "  метрики: $(xcom "$run" build_customer_report)"
  expect "$(task_state "$run" register_delivery_incidents)" success "ветка инцидентов выбрана"
  expect "$(task_state "$run" no_incidents)" skipped "ветка no_incidents пропущена"
  echo "  клиентов в инцидентах: $(xcom "$run" register_delivery_incidents)"
  expect_mail "$mails_before" "[Airflow] $DAG: отчёт за 2026-12-02 готов"
}

scenario_3() {
  echo "3. База-источник остановлена до шага загрузки — повторы с растущей паузой, затем успех"
  local before mails_before run
  before=$(latest_run); mails_before=$(mail_count)
  docker compose stop marketing-db >/dev/null 2>&1
  echo "  marketing-db остановлена"
  upload_and_notify 2026-12-01
  run=$(wait_new_run "$before")
  for _ in $(seq 60); do
    [[ "$(task_state "$run" load_delivery_statuses)" == up_for_retry ]] && break
    sleep 2
  done
  expect "$(task_state "$run" load_delivery_statuses)" up_for_retry "загрузка упала и ждёт повтора"
  docker compose start marketing-db >/dev/null 2>&1
  echo "  marketing-db запущена снова"
  expect "$(wait_run "$run")" success "пайплайн завершён успешно после повтора"
  show_run "$run"
  expect "$(api "$API/api/v2/dags/$DAG/dagRuns/$(enc "$run")/taskInstances/load_delivery_statuses" | jq -r .try_number)" 2 "загрузка прошла со второй попытки"
  expect_mail "$mails_before" "[Airflow] $DAG: отчёт за 2026-12-01 готов"
}

scenario_4() {
  echo "4. Битый файл 2026-12-03 (неизвестный статус) — шаг падает сразу без повторов, письмо о сбое"
  local before mails_before run
  before=$(latest_run); mails_before=$(mail_count)
  upload_and_notify 2026-12-03
  run=$(wait_new_run "$before")
  expect "$(wait_run "$run")" failed "пайплайн завершён с ошибкой"
  show_run "$run"
  expect "$(api "$API/api/v2/dags/$DAG/dagRuns/$(enc "$run")/taskInstances/load_delivery_statuses" | jq -r .try_number)" 1 "без повторов: ошибка данных"
  expect_mail "$mails_before" "[Airflow] $DAG: СБОЙ на шаге load_delivery_statuses"
}

if [[ $# -gt 0 ]]; then
  "scenario_$1"
else
  for s in 1 2 3 4; do "scenario_$s"; echo; done
fi
echo "Письма в Mailpit ($MAIL):"
mails
exit $FAILED
