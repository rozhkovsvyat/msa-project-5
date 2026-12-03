#!/usr/bin/env bash
# Сценарии задания 3 на MiniKube после `kubectl apply -k k8s` (см. README).
#   ./run-scenarios.sh        — стенд, все сценарии, итог
#   ./run-scenarios.sh 3      — один сценарий
# Нужны bash, kubectl, jq; текущий контекст kubectl — MiniKube. Linux, macOS, Git Bash.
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
show() { printf '$ %s\n' "$*"; }

msk_now() {  # Москва — UTC+3 круглый год; date -u +%H:%M:%S одинаково работает в GNU и BSD
  local h m s
  IFS=: read -r h m s < <(date -u +%H:%M:%S)
  printf '%02d:%s:%s' $(( (10#$h + 3) % 24 )) "$m" "$s"
}

sql() { k exec analytics-db-0 -- psql -U postgres -d logistics -tA -c "$1" | tr -d '\r'; }

viewer() {  # под для просмотра хранилища выгрузок
  k get pod exports-viewer >/dev/null 2>&1 || k apply -f k8s/demo/exports-viewer.yaml >/dev/null
  k wait --for=condition=Ready pod/exports-viewer --timeout=120s >/dev/null
}

job_log() { k logs -l "job-name=$1" --tail=-1; }   # все попытки Job, включая упавшие
log_field() { job_log "$1" | jqr -r "select(.event==\"export_finished\") | .$2" | tail -1; }
started_field() { job_log "$1" | jqr -r "select(.event==\"export_started\") | .$2" | tail -1; }

create_job() {  # create_job <имя> [ПЕРЕМЕННАЯ=значение ...] — Job из шаблона CronJob
  local name=$1 env='[]' kv
  shift
  for kv in "$@"; do
    env=$(jq -c --arg n "${kv%%=*}" --arg v "${kv#*=}" '. + [{"name": $n, "value": $v}]' <<<"$env")
  done
  k delete job "$name" --ignore-not-found >/dev/null
  k create job "$name" --from="cronjob/$CJ" --dry-run=client -o json \
    | jq --argjson env "$env" '.spec.template.spec.containers[0].env += $env' | k apply -f -
}

wait_job() {  # ждём, пока Job завершится успешно или упадёт окончательно
  local job=$1 status
  for _ in $(seq 300); do
    status=$(k get job "$job" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}')
    [[ "$status" == *Complete* ]] && { echo Complete; return; }
    [[ "$status" == *Failed* ]] && { echo Failed; return; }
    sleep 1
  done
  echo Timeout
}

check_export() {  # строк в файле столько же, сколько в БД за окно; _SUCCESS на месте
  local job=$1 start end target rows expected lines manifest_rows
  start=$(started_field "$job" window_start)
  end=$(started_field "$job" window_end)
  target=$(started_field "$job" target)
  rows=$(log_field "$job" rows)
  expected=$(sql "select count(*) from shipments where updated_at >= '$start' and updated_at < '$end'")
  echo "  окно [$start; $end), файл $target"
  [[ "$rows" == "$expected" ]] && ok "выгружено $rows строк, в БД за окно $expected" || fail "выгружено $rows, в БД $expected"
  viewer
  lines=$(k exec exports-viewer -- sh -c "wc -l < '$target'" | tr -d '\r ')
  manifest_rows=$(k exec exports-viewer -- cat "${target%/*}/_SUCCESS" | jqr -r .rows)
  [[ "$lines" == "$((expected + 1))" ]] && ok "в CSV $lines строк = заголовок + $expected" || fail "в CSV $lines строк"
  [[ "$manifest_rows" == "$expected" ]] && ok "_SUCCESS: rows=$manifest_rows" || fail "_SUCCESS: rows=$manifest_rows"
}

scenario_0() {
  step "0. Стенд"
  show kubectl version; kubectl version
  echo; show kubectl config current-context; kubectl config current-context
  echo; show kubectl -n "$NS" get cronjob,statefulset,pvc,pods; k get cronjob,statefulset,pvc,pods
  echo; show "kubectl -n $NS get cronjob $CJ -o json | jq '{…настройки…}'"
  k get cronjob "$CJ" -o json | jqr '{
      schedule: .spec.schedule, timeZone: .spec.timeZone, concurrencyPolicy: .spec.concurrencyPolicy,
      startingDeadlineSeconds: .spec.startingDeadlineSeconds,
      backoffLimit: .spec.jobTemplate.spec.backoffLimit,
      activeDeadlineSeconds: .spec.jobTemplate.spec.activeDeadlineSeconds,
      podFailurePolicy: .spec.jobTemplate.spec.podFailurePolicy.rules,
      restartPolicy: .spec.jobTemplate.spec.template.spec.restartPolicy}'
}

scenario_1() {
  step "1. Ручной запуск задачи из CronJob"
  create_job manual-run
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
  local h m s add=1 total hour minute
  IFS=: read -r h m s < <(date -u +%H:%M:%S)
  (( 10#$s >= 45 )) && add=2   # запас до срабатывания не меньше 15 с
  total=$(( ((10#$h + 3) * 60 + 10#$m + add) % 1440 ))
  hour=$(( total / 60 )); minute=$(( total % 60 ))
  trap restore_schedule EXIT   # вернуть расписание, даже если сценарий упадёт
  k patch cronjob "$CJ" --type=merge -p "{\"spec\":{\"schedule\":\"$minute $hour * * *\"}}" >/dev/null
  echo "  расписание временно: '$minute $hour * * *' (Europe/Moscow), сейчас $(msk_now) МСК"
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
    [[ "$sha1" == "$sha2" ]] && ok "то же окно, данные не менялись: sha256 совпадает с ручным запуском" || fail "sha256 различается"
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
  echo "  БД остановлена в $(msk_now) МСК"
  create_job retry-run
  for _ in $(seq 120); do
    [[ "$(k get job retry-run -o jsonpath='{.status.failed}')" -ge 1 ]] 2>/dev/null && break
    sleep 1
  done
  ok "попытка 1 упала: $(job_log retry-run | jqr -r 'select(.event=="export_failed") | .error + ": " + .message' | head -1)"
  k scale statefulset analytics-db --replicas=1
  k rollout status statefulset/analytics-db --timeout=180s >/dev/null
  echo "  БД снова готова в $(msk_now) МСК"
  [[ $(wait_job retry-run) == Complete ]] && ok "Job retry-run: Complete" || fail "Job retry-run не завершилась"
  k get pods -l job-name=retry-run --sort-by=.metadata.creationTimestamp \
    -o custom-columns='POD:.metadata.name,STATUS:.status.phase,STARTED:.status.startTime'
  echo "  попыток: упало $(k get job retry-run -o jsonpath='{.status.failed}'), успешно $(k get job retry-run -o jsonpath='{.status.succeeded}')"
  local failed_pod
  failed_pod=$(k get pods -l job-name=retry-run -o jsonpath='{range .items[?(@.status.phase=="Failed")]}{.metadata.name}{"\n"}{end}' | head -1)
  echo; show kubectl -n "$NS" logs "$failed_pod"; k logs "$failed_pod"
  check_export retry-run
}

scenario_4() {
  step "4. Догрузка пропущенных суток: окно на сутки раньше (EXPORT_DAYS_BACK=1)"
  create_job backfill-1 EXPORT_DAYS_BACK=1
  [[ $(wait_job backfill-1) == Complete ]] && ok "Job backfill-1: Complete" || fail "догрузка не завершилась"
  job_log backfill-1
  check_export backfill-1
}

scenario_5() {
  step "5. Ошибка в настройках: Job завершается сразу, без повторов"
  create_job bad-config EXPORT_CUTOFF=25:99
  [[ $(wait_job bad-config) == Failed ]] && ok "Job bad-config: Failed" || fail "Job bad-config не упала"
  job_log bad-config
  local failed reason
  failed=$(k get job bad-config -o jsonpath='{.status.failed}')
  reason=$(k get job bad-config -o jsonpath='{.status.conditions[?(@.type=="Failed")].reason}')
  [[ "$failed" == 1 ]] && ok "попыток: 1 (backoffLimit 3 не расходуется)" || fail "попыток: $failed"
  [[ "$reason" == PodFailurePolicy ]] && ok "причина: $reason — код выхода 2 по правилу FailJob" || fail "причина: $reason"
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
  k exec exports-viewer -- sh -c 'd=$(ls -d /exports/shipments/dt=* | tail -1); cat "$d/_SUCCESS"; echo; head -4 "$d/shipments.csv"'
}

if [[ $# -gt 0 ]]; then
  for s in "$@"; do "scenario_$s"; done
else
  scenario_0; scenario_1; scenario_2; scenario_3; scenario_4; scenario_5; summary
fi
