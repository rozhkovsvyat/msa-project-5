#!/usr/bin/env bash
# Сценарии задания 3 на MiniKube после `kubectl apply -k k8s` (см. README).
#   ./run-scenarios.sh        — все сценарии по порядку
#   ./run-scenarios.sh 3      — один сценарий
# Нужны bash, kubectl, jq. Текущий контекст kubectl — MiniKube.
set -euo pipefail
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1   # Git Bash на Windows: не превращать /exports/... в пути Windows

NS=logistics
CJ=shipments-export
SCHEDULE='0 20 * * *'
k() { kubectl -n "$NS" "$@"; }
jqr() { jq "$@" | tr -d '\r'; }

step() { printf '\n=== %s ===\n' "$*"; }
ok()   { printf 'OK   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; exit 1; }

sql() {  # psql от имени владельца БД внутри пода БД
  k exec analytics-db-0 -- psql -U postgres -d logistics -tA -c "$1"
}

viewer() {  # под для просмотра хранилища выгрузок
  if ! k get pod exports-viewer >/dev/null 2>&1; then
    k apply -f k8s/demo/exports-viewer.yaml >/dev/null
  fi
  k wait --for=condition=Ready pod/exports-viewer --timeout=120s >/dev/null
}

job_log() { k logs -l "job-name=$1" --tail=-1; }   # все попытки Job, включая упавшие
log_field() { job_log "$1" | jqr -r "select(.event==\"export_finished\") | .$2" | tail -1; }
started_field() { job_log "$1" | jqr -r "select(.event==\"export_started\") | .$2" | tail -1; }

wait_job() {  # ждём, пока Job завершится успешно или упадёт окончательно
  local job=$1 timeout=${2:-300} status
  for _ in $(seq "$timeout"); do
    status=$(k get job "$job" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}')
    [[ "$status" == *Complete* ]] && { echo Complete; return; }
    [[ "$status" == *Failed* ]] && { echo Failed; return; }
    sleep 1
  done
  echo Timeout
}

check_export() {  # строк в файле столько же, сколько в БД за окно; _SUCCESS на месте
  local job=$1 start end rows expected target
  start=$(started_field "$job" window_start)
  end=$(started_field "$job" window_end)
  target=$(started_field "$job" target)
  rows=$(log_field "$job" rows)
  expected=$(sql "select count(*) from shipments where updated_at >= '$start' and updated_at < '$end'" | tr -d '\r')
  echo "  окно [$start; $end), файл $target"
  [[ "$rows" == "$expected" ]] && ok "выгружено $rows строк, в БД за окно $expected" || fail "выгружено $rows, в БД $expected"
  viewer
  local lines manifest_rows
  lines=$(k exec exports-viewer -- sh -c "wc -l < '$target'" | tr -d '\r ')
  manifest_rows=$(k exec exports-viewer -- cat "$(dirname "$target")/_SUCCESS" | jqr -r .rows)
  [[ "$lines" == "$((expected + 1))" ]] && ok "в CSV $lines строк = заголовок + $expected" || fail "в CSV $lines строк"
  [[ "$manifest_rows" == "$expected" ]] && ok "_SUCCESS: rows=$manifest_rows" || fail "_SUCCESS: rows=$manifest_rows"
}

scenario_1() {
  step "1. Ручной запуск задачи из CronJob"
  k delete job manual-run --ignore-not-found >/dev/null
  k create job manual-run --from="cronjob/$CJ"
  [[ $(wait_job manual-run) == Complete ]] && ok "Job manual-run: Complete" || fail "Job manual-run не завершилась"
  job_log manual-run
  check_export manual-run
}

restore_schedule() {
  k patch cronjob "$CJ" --type=merge -p "{\"spec\":{\"schedule\":\"$SCHEDULE\"}}" >/dev/null
  echo "  расписание возвращено: '$(k get cronjob "$CJ" -o jsonpath='{.spec.schedule}')' ($(k get cronjob "$CJ" -o jsonpath='{.spec.timeZone}'))"
}

scenario_2() {
  step "2. Запуск по расписанию (временное расписание по Москве), повтор того же окна"
  # Москва — UTC+3 без перехода на летнее время. Ставим ближайшую минуту с запасом ≥ 15 с.
  local add=1
  (( 10#$(date -u +%S) >= 45 )) && add=2
  local minute hour
  minute=$(date -u -d "+3 hours +$add minutes" +%-M)
  hour=$(date -u -d "+3 hours +$add minutes" +%-H)
  trap restore_schedule EXIT   # вернуть расписание, даже если сценарий упадёт
  k patch cronjob "$CJ" --type=merge -p "{\"spec\":{\"schedule\":\"$minute $hour * * *\"}}" >/dev/null
  echo "  расписание временно: '$minute $hour * * *' (Europe/Moscow), сейчас $(date -u -d '+3 hours' +%H:%M:%S) МСК"
  local before job=""
  before=$(k get jobs -l app.kubernetes.io/name=shipments-export -o name | sort)
  for _ in $(seq 240); do
    job=$(comm -13 <(echo "$before") <(k get jobs -l app.kubernetes.io/name=shipments-export -o name | sort) | head -1)
    [[ -n "$job" ]] && break
    sleep 1
  done
  [[ -n "$job" ]] || fail "CronJob не создал Job"
  job=${job#job.batch/}
  local owner scheduled
  owner=$(k get job "$job" -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}')
  scheduled=$(k get job "$job" -o jsonpath='{.metadata.annotations.batch\.kubernetes\.io/cronjob-scheduled-timestamp}')
  ok "CronJob создал $job (владелец $owner, плановое время $scheduled)"
  [[ $(wait_job "$job") == Complete ]] && ok "Job $job: Complete" || fail "Job $job не завершилась"
  job_log "$job"
  check_export "$job"
  local sha1 sha2
  sha1=$(log_field manual-run sha256 || true)
  sha2=$(log_field "$job" sha256)
  if [[ -n "$sha1" ]]; then
    [[ "$sha1" == "$sha2" ]] && ok "то же окно, тот же файл: sha256 совпадает с ручным запуском" || fail "sha256 различается"
  fi
  echo "  последний запуск по расписанию: $(k get cronjob "$CJ" -o jsonpath='{.status.lastScheduleTime}')"
  restore_schedule
  trap - EXIT
}

scenario_3() {
  step "3. БД недоступна в момент запуска: повтор новым подом"
  k delete job retry-run --ignore-not-found >/dev/null
  k scale statefulset analytics-db --replicas=0
  k wait --for=delete pod/analytics-db-0 --timeout=120s >/dev/null 2>&1 || true
  echo "  БД остановлена в $(date -u -d '+3 hours' +%H:%M:%S) МСК"
  k create job retry-run --from="cronjob/$CJ"
  for _ in $(seq 120); do
    [[ $(k get job retry-run -o jsonpath='{.status.failed}') -ge 1 ]] 2>/dev/null && break
    sleep 1
  done
  ok "попытка 1 упала: $(job_log retry-run | jqr -r 'select(.event=="export_failed") | .error + ": " + .message' | head -1)"
  k scale statefulset analytics-db --replicas=1
  k rollout status statefulset/analytics-db --timeout=180s >/dev/null
  echo "  БД снова готова в $(date -u -d '+3 hours' +%H:%M:%S) МСК"
  [[ $(wait_job retry-run) == Complete ]] && ok "Job retry-run: Complete" || fail "Job retry-run не завершилась"
  k get pods -l job-name=retry-run --sort-by=.metadata.creationTimestamp \
    -o custom-columns='POD:.metadata.name,STATUS:.status.phase,STARTED:.status.startTime'
  echo "  попыток: упало $(k get job retry-run -o jsonpath='{.status.failed}'), успешно $(k get job retry-run -o jsonpath='{.status.succeeded}')"
  check_export retry-run
}

scenario_4() {
  step "4. Догрузка пропущенных суток: окно до 2026-12-01 20:00"
  local end=2026-12-01T20:00:00+03:00
  k delete job backfill-2026-12-01 --ignore-not-found >/dev/null
  k create job backfill-2026-12-01 --from="cronjob/$CJ" --dry-run=client -o json \
    | jq --arg end "$end" '.spec.template.spec.containers[0].env += [{"name":"EXPORT_WINDOW_END","value":$end}]' \
    | k apply -f -
  [[ $(wait_job backfill-2026-12-01) == Complete ]] && ok "Job backfill-2026-12-01: Complete" || fail "догрузка не завершилась"
  job_log backfill-2026-12-01
  check_export backfill-2026-12-01
}

summary() {
  step "Итог в кластере"
  k get cronjob "$CJ"
  echo
  k get jobs -l app.kubernetes.io/name=shipments-export
  echo
  k get pods -l app.kubernetes.io/name=shipments-export
  echo
  viewer
  k exec exports-viewer -- sh -c 'cd /exports && for f in shipments/*/*; do ls -l "$f"; done'
  echo
  k exec exports-viewer -- cat /exports/shipments/dt=2026-12-02/_SUCCESS
  echo
  k exec exports-viewer -- head -4 /exports/shipments/dt=2026-12-02/shipments.csv
}

if [[ $# -gt 0 ]]; then
  for s in "$@"; do "scenario_$s"; done
else
  scenario_1; scenario_2; scenario_3; scenario_4; summary
fi
