#!/usr/bin/env bash
# Сценарии задания 6 на полном стенде (стек задания 5 + POST /imports, трейсинг, клиент).
#   cp .env.example .env
#   docker compose down -v && docker compose up -d --build
#   docker compose --profile client build client
#   ./run-scenarios.sh 2>&1 | tee run-scenarios.log
# Нужны bash, curl, grep, od и Docker Compose; jq берётся из образа клиента. Проверено на Git Bash 5 (Windows 11).
# Каждый сценарий: клиент вызывает POST /imports с заголовком traceparent → строки клиента и сервиса с одним trace.id
# в выводе контейнеров (logs/sN-*.jsonl) → те же строки в Elasticsearch, куда их везут Filebeat и Logstash.
# Спаны клиента и сервиса — в Jaeger (API v3, порт 16686): одно дерево клиент → запрос → задание → шаги.
set -uo pipefail
export MSYS_NO_PATHCONV=1 # Git Bash на Windows не должен переписывать пути вида /data/...
cd "$(dirname "$0")"
eval "$(grep -E '^[A-Z_]+=' .env | tr -d '\r')"
P=${COMPOSE_PROJECT_NAME:-msa5-task6} # имя проекта compose: по умолчанию из compose-файла, можно задать своё, чтобы поднять стенд рядом с другим
FAILS=0
T0=$(date +%s)
LOADER=http://127.0.0.1:18080
PROM=http://127.0.0.1:19090
ES=http://127.0.0.1:19200
JAEGER=http://127.0.0.1:16686
mkdir -p logs

ok() { echo "  OK   $*"; }
fail() { echo "  FAIL $*"; FAILS=$((FAILS + 1)); }
check() { local desc=$1; shift; if "$@"; then ok "$desc"; else fail "$desc"; fi; }
say() { echo "  [$(date +%H:%M:%S)] $*"; }
step() { echo; echo "== $*"; }
dc() { docker compose -p "$P" "$@"; }
# Каталог скрипта в виде, который принимает docker run -v: pwd -W есть только в MSYS/Git Bash и даёт путь Windows,
# на Linux и macOS — обычный pwd.
host_dir() { if pwd -W > /dev/null 2>&1; then pwd -W; else pwd; fi; }
# Состояние постоянных контейнеров стенда, по строке на контейнер:
# имя | сервис compose | статус | health (- если healthcheck не задан) | RestartCount | код выхода | OOMKilled |
# время запуска. Разовые контейнеры (docker compose run — клиент и режим cli) не берутся: их удаляет сам прогон.
container_state() {
  docker inspect \
    --format '{{.Name}} {{index .Config.Labels "com.docker.compose.service"}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}} {{.RestartCount}} {{.State.ExitCode}} {{.State.OOMKilled}} {{.State.StartedAt}}' \
    $(docker ps -aq --filter "label=com.docker.compose.project=$P" --filter "label=com.docker.compose.oneoff=False") |
    sed 's#^/##' | sort
}
# all_running — в конце прогона долгоживущие контейнеры работают и healthy (где healthcheck задан), а разовые
# настройки Elasticsearch и Kibana (es-setup, kibana-setup) завершились с кодом 0.
all_running() {
  local bad=0 name svc state health restarts exit oom started
  while read -r name svc state health restarts exit oom started; do
    case "$svc" in
      es-setup | kibana-setup)
        if [ "$state" != exited ] || [ "$exit" != 0 ]; then
          echo "    $name: ожидался exited 0, а $state (код выхода $exit)"; bad=1
        fi ;;
      *)
        if [ "$state" != running ]; then
          echo "    $name: $state, а не running"; bad=1
        elif [ "$health" != "-" ] && [ "$health" != healthy ]; then
          echo "    $name: проверка здоровья — $health, а не healthy"; bad=1
        fi ;;
    esac
  done < logs/state-after.txt
  [ "$bad" = 0 ]
}
# no_oom — ни один контейнер не был убит нехваткой памяти.
no_oom() {
  local bad=0 name svc state health restarts exit oom started
  while read -r name svc state health restarts exit oom started; do
    [ "$oom" = false ] || { echo "    $name: OOMKilled=$oom"; bad=1; }
  done < logs/state-after.txt
  [ "$bad" = 0 ]
}
# no_restarts — RestartCount и время запуска те же, что в снимке до сценариев. loader сценарий 11 останавливает
# и поднимает сам скрипт, поэтому его время запуска меняется по замыслу сценария и из сравнения исключён.
no_restarts() {
  awk '
    NR == FNR { rc[$1] = $5; st[$1] = $8; next }
    $2 != "loader" && $1 in rc && (rc[$1] != $5 || st[$1] != $8) {
      printf "    %s: перезапусков %s -> %s, время запуска %s -> %s\n", $1, rc[$1], $5, st[$1], $8; bad = 1 }
    END { exit bad }
  ' logs/state-before.txt logs/state-after.txt
}
# jq есть в образе клиента: на машине он не нужен.
jqc() { docker run --rm -i --entrypoint jq import-client:task6 "$@"; }
# Сжатый вид строки лога: trace.id (начало), span.id, уровень, сервис, метод и путь, сообщение.
brief() {
  jqc -r '["    " + (."trace.id" // "-")[0:8] + "…", (."span.id" // "-"), .log.level, .service.name,
    ((.http.request.method // "") + " " + (.url.path // "")), (.message[0:100])] | join(" | ")'
}
trace_of() { grep -o '"trace.id":"[0-9a-f]*"' "$1" | head -1 | cut -d'"' -f4; }

# es_count <запрос Lucene> [поток] — число строк в Elasticsearch. Запрос идёт через stdin: аргументы curl на Windows
# приходят в кодировке ANSI, и кириллица в них ломается.
es_count() {
  printf '%s' "$1" | curl -s --get "$ES/${2:-batch-*}/_count" --data-urlencode 'q@-' | grep -o '"count":[0-9]*' | cut -d: -f2
}

# jaeger_spans <trace id> — трасса из Jaeger (API v3, OTLP JSON), по строке на спан:
# сервис | имя спана | span id | родитель (- у корня) | длительность | статус (ERROR или -).
jaeger_spans() {
  curl -s "$JAEGER/api/v3/traces/$1" | jqc -r '.result.resourceSpans[]?
    | (.resource.attributes[] | select(.key == "service.name") | .value.stringValue) as $svc
    | .scopeSpans[].spans[]
    | [$svc, .name, .spanId, (if (.parentSpanId // "") == "" then "-" else .parentSpanId end),
       ((((.endTimeUnixNano | tonumber) - (.startTimeUnixNano | tonumber)) / 1000000 | floor | tostring) + " мс"),
       (if .status.code == 2 then "ERROR" else "-" end)] | join(" | ")' 2> /dev/null
}
# span_of <файл jaeger_spans> <имя спана> — его span id.
span_of() { awk -F' [|] ' -v n="$2" '$2 == n { print $3; exit }' "$1"; }

# wait_for <секунд> <описание> <команда...> — ждать, пока команда не станет успешной, проверяя каждые 3 с.
wait_for() {
  local limit=$1 desc=$2 start=$SECONDS; shift 2
  while ! "$@"; do
    if (( SECONDS - start >= limit )); then fail "$desc (не дождались за ${limit} с)"; return 1; fi
    sleep 3
  done
  ok "$desc (через $((SECONDS - start)) с)"
}

# run_client <N> [--no-deps|-e ...] client <objectId> — клиент в своём контейнере $P-client-sN, без --rm: файл лога
# живёт до конца прогона, а сами контейнеры удаляются в конце. Без --rm Filebeat читает обычный файл контейнера.
run_client() {
  local n=$1; shift
  docker rm -f "$P-client-s$n" > /dev/null 2>&1
  dc --profile client run -T --name "$P-client-s$n" "$@" 2> /dev/null > "logs/s$n-client.jsonl"
  CLIENT_CODE=$?
  say "клиент (код выхода $CLIENT_CODE):"
  brief < "logs/s$n-client.jsonl"
}

# server_lines <N> <trace id> — строки сервиса с этим trace.id из вывода контейнера loader.
server_lines() {
  dc logs --no-log-prefix loader 2> /dev/null | grep "\"trace.id\":\"$2\"" > "logs/s$1-server.jsonl"
  SERVER_LINES=$(wc -l < "logs/s$1-server.jsonl" | tr -d ' ')
  SPANS=$(grep -o '"span.id":"[0-9a-f]*"' "logs/s$1-server.jsonl" | sort -u | wc -l | tr -d ' ')
  say "сервис: строк с этим trace.id $SERVER_LINES, разных span.id $SPANS"
  brief < "logs/s$1-server.jsonl"
}

# client_is <N> <код выхода> <HTTP> [итог] — код выхода клиента и его итоговая строка.
client_is() { [ "$CLIENT_CODE" = "$2" ] && grep -q "\"status_code\":$3${4:+.*\"outcome\":\"$4\"}" "logs/s$1-client.jsonl"; }

# in_es <trace id> <сколько строк> — в Elasticsearch столько же строк этой трассы, сколько в выводе контейнеров.
in_es() { curl -s -XPOST "$ES/batch-*/_refresh" > /dev/null; [ "$(es_count "trace.id:$1")" = "$2" ]; }

# Полная проверка одного вызова клиента: тот же trace.id у сервиса, строки в Elasticsearch.
same_trace() {
  local n=$1 trace client_lines
  trace=$(trace_of "logs/s$n-client.jsonl")
  client_lines=$(grep -c '^{' "logs/s$n-client.jsonl")
  server_lines "$n" "$trace"
  check "сервис продолжил трассу клиента: строк сервиса с trace.id ${trace:0:8}… — $SERVER_LINES" test "$SERVER_LINES" -gt 0
  wait_for 120 "в Elasticsearch все $((client_lines + SERVER_LINES)) строки трассы (клиент $client_lines + сервис $SERVER_LINES)" \
    in_es "$trace" "$((client_lines + SERVER_LINES))"
  TRACE=$trace
}

echo "Стенд $P: $(date -u +%Y-%m-%dT%H:%M:%SZ), по местному времени $(date '+%Y-%m-%d %H:%M:%S UTC%:z') — время в [скобках] ниже местное"
dc ps --format '  {{.Service}}: {{.Image}} — {{.Status}}'
# Снимок состояния контейнеров до сценариев: с ним в конце прогона сверяются RestartCount и время запуска.
container_state > logs/state-before.txt

# ---------------------------------------------------------------------------------------------------------------------
step "1. Успешная загрузка: клиент создаёт traceparent, сервис продолжает трассу (запрос → задание → шаги)"
run_client 1 client wh-01/2026-11-30_1.csv
check "клиент: код 0, HTTP 200, COMPLETED" client_is 1 0 200 COMPLETED
same_trace 1
check "у сервиса не меньше трёх span.id: запрос, задание, шаг ($SPANS)" test "$SPANS" -ge 3
check "в строках запроса есть url.path=/imports и метод POST" grep -q '"url":{"path":"/imports"},"http":{"request":{"method":"POST"}}' logs/s1-server.jsonl
check "в Elasticsearch строки клиента (service.name:import-client) этой трассы — 2" test "$(es_count "trace.id:$TRACE AND service.name:import-client")" = 2
say "span.id в Elasticsearch по сервисам (запрос, задание, шаги):"
curl -s "$ES/batch-*/_search?size=0&filter_path=aggregations.s.buckets.key,aggregations.s.buckets.sp.buckets.key" \
  -H 'Content-Type: application/json' \
  -d '{"query":{"term":{"trace.id":"'"$TRACE"'"}},"aggs":{"s":{"terms":{"field":"service.name"},"aggs":{"sp":{"terms":{"field":"span.id","size":20}}}}}}' | sed 's/^/    /'; echo
S1_TRACE=$TRACE
S1_CLIENT_SPAN=$(grep -o '"span.id":"[0-9a-f]*"' logs/s1-client.jsonl | head -1 | cut -d'"' -f4)
j1_ready() {
  jaeger_spans "$S1_TRACE" > logs/s1-jaeger.txt
  [ "$(grep -c '^import-client ' logs/s1-jaeger.txt)" = 1 ] && [ "$(grep -c '^batch-processing ' logs/s1-jaeger.txt)" -ge 4 ]
}
wait_for 60 "трасса сценария 1 есть в Jaeger: спан import-client и спаны batch-processing" j1_ready
say "Jaeger, $JAEGER/api/v3/traces/$S1_TRACE — сервис | спан | span id | родитель | длительность | статус:"
sed 's/^/    /' logs/s1-jaeger.txt
REQ1=$(span_of logs/s1-jaeger.txt 'http post /imports')
JOB1=$(span_of logs/s1-jaeger.txt import-product-job)
check "в Jaeger одна трасса из $(wc -l < logs/s1-jaeger.txt | tr -d ' ') спанов, корень — спан клиента $S1_CLIENT_SPAN из его строк лога" \
  grep -q "^import-client | POST /imports | $S1_CLIENT_SPAN | - |" logs/s1-jaeger.txt
j1_tree() {
  grep -q "| http post /imports | $REQ1 | $S1_CLIENT_SPAN |" logs/s1-jaeger.txt &&
    grep -q "| import-product-job | $JOB1 | $REQ1 |" logs/s1-jaeger.txt &&
    grep -q "| load-step | [0-9a-f]* | $JOB1 |" logs/s1-jaeger.txt &&
    grep -q "| apply-step | [0-9a-f]* | $JOB1 |" logs/s1-jaeger.txt
}
check "дерево: клиент → запрос сервиса → задание import-product-job → шаги load-step и apply-step" j1_tree
check "span.id запроса ($REQ1) и задания ($JOB1) в Jaeger — те же, что в строках лога сервиса" \
  bash -c "grep -q '\"span.id\":\"$REQ1\"' logs/s1-server.jsonl && grep -q '\"span.id\":\"$JOB1\"' logs/s1-server.jsonl"

step "2. Тот же файл ещё раз: ALREADY_LOADED, HTTP 200, своя трасса"
run_client 2 client wh-01/2026-11-30_1.csv
check "клиент: код 0, HTTP 200, ALREADY_LOADED" client_is 2 0 200 ALREADY_LOADED
same_trace 2
check "trace.id новый, не как в сценарии 1" test "$TRACE" != "$S1_TRACE"

step "3. 5 ошибочных строк из 9 (лимит 10): файл загружен, отклонённые строки — WARN с тем же trace.id в batch-errors"
run_client 3 client wh-02/2026-12-04_1.csv
check "клиент: код 0, HTTP 200, COMPLETED" client_is 3 0 200 COMPLETED
same_trace 3
WARN_LINES=$(grep -c '"level":"WARN"' logs/s3-server.jsonl)
check "строки WARN сервиса этой трассы ($WARN_LINES) — все в batch-errors" test "$(es_count "trace.id:$TRACE AND log.level:WARN" batch-errors)" = "$WARN_LINES"
S3_TRACE=$TRACE

step "4. 12 ошибочных строк: DATA_ERROR, HTTP 422 (Pub/Sub получил бы 200), остатки не изменены"
run_client 4 client wh-03/2026-12-05_1.csv
check "клиент: код 1, HTTP 422, DATA_ERROR" client_is 4 1 422 DATA_ERROR
same_trace 4
check "строка ERROR клиента этой трассы — в batch-errors" test "$(es_count "trace.id:$TRACE AND service.name:import-client AND log.level:ERROR" batch-errors)" = 1
check "строка итога сервиса: import.outcome=DATA_ERROR, import.api_status=422, event.outcome=failure от Logstash" \
  test "$(es_count "trace.id:$TRACE AND import.outcome:DATA_ERROR AND import.api_status:422 AND event.outcome:failure")" = 1
# Итог неуспешной загрузки и «Загрузка FAILED» пишутся на уровне INFO, но Logstash кладёт их в batch-errors (задание 5).
check "строки итога и «Загрузка FAILED» (уровень INFO) — в batch-errors" bash -c \
  "[ \"\$(printf '%s' 'trace.id:$TRACE AND (event.outcome:failure OR import.job_status:FAILED)' | curl -s --get '$ES/batch-errors/_count' --data-urlencode 'q@-' | grep -o '\"count\":[0-9]*' | cut -d: -f2)\" = 2 ]"
S4_TRACE=$TRACE

step "5. Файла нет: FILE_NOT_FOUND, HTTP 404 (Pub/Sub получил бы 400)"
run_client 5 client wh-01/2026-12-03_1.csv
check "клиент: код 1, HTTP 404, FILE_NOT_FOUND" client_is 5 1 404 FILE_NOT_FOUND
same_trace 5
check "строка итога сервиса: import.outcome=FILE_NOT_FOUND, import.http_status=400 (Pub/Sub), import.api_status=404" \
  test "$(es_count "trace.id:$TRACE AND import.outcome:FILE_NOT_FOUND AND import.http_status:400 AND import.api_status:404")" = 1

step "6. Дата отчёта позже сегодняшней: FUTURE_DATE, HTTP 422"
run_client 6 client wh-01/2099-01-01_1.csv
check "клиент: код 1, HTTP 422, FUTURE_DATE" client_is 6 1 422 FUTURE_DATE
same_trace 6

step "7. Путь за пределами бакета: HTTP 400, загрузка не начата"
run_client 7 client ../etc/passwd
check "клиент: код 1, HTTP 400, BAD_NAME" client_is 7 1 400 BAD_NAME
same_trace 7

step "8. Запрос без traceparent и со строкой запроса: сервис начинает свою трассу и возвращает её id; строки запроса в логе нет"
curl -s -X POST -H 'Content-Type: application/json' --data '{"objectId":"wh-01/2026-12-01_1.csv"}' \
  "$LOADER/imports?token=secret" > logs/s8-response.json
say "ответ: $(cat logs/s8-response.json)"
S8_TRACE=$(jqc -r .traceId < logs/s8-response.json)
server_lines 8 "$S8_TRACE"
check "сервис создал свою трассу (${S8_TRACE:0:8}…), строк с ней $SERVER_LINES" test "$SERVER_LINES" -gt 0
wait_for 120 "строки этой трассы в Elasticsearch ($SERVER_LINES)" in_es "$S8_TRACE" "$SERVER_LINES"
check "слова secret нет ни в выводе сервиса, ни в Elasticsearch" bash -c \
  "[ \$(docker compose -p $P logs --no-log-prefix loader 2>/dev/null | grep -c secret) = 0 ] && [ \"\$(printf secret | curl -s --get '$ES/batch-*/_count' --data-urlencode 'q@-' | grep -o '\"count\":[0-9]*' | cut -d: -f2)\" = 0 ]"

step "9. Push-запрос Pub/Sub по-прежнему работает: своя трасса, url.path=/pubsub/push"
say "push: $(curl -s -o /dev/null -w 'HTTP %{http_code}' -X POST -H 'Content-Type: application/json' \
  --data '{"message":{"attributes":{"objectId":"wh-01/2026-12-01_2.csv"},"messageId":"m-task6"},"subscription":"s"}' \
  "$LOADER/pubsub/push")"
dc logs --no-log-prefix loader 2> /dev/null | grep '"url":{"path":"/pubsub/push"}' > logs/s9-server.jsonl
check "строки запроса /pubsub/push с trace.id есть ($(wc -l < logs/s9-server.jsonl | tr -d ' '))" grep -q '"trace.id":"[0-9a-f]\{32\}"' logs/s9-server.jsonl
brief < logs/s9-server.jsonl

step "10. Метрики задания 5 видят и новый эндпоинт: RED для POST /imports, таймеры задания Spring Batch"
sleep 20 # агент собирает метрики раз в 15 с и пересылает в основной Prometheus
promq() { docker compose -p "$P" exec -T prometheus promtool query instant http://localhost:9090 "$1" 2>&1 | sed -E 's/ @\[[0-9.]+\]$//; s/^/    /'; }
say "запросы POST /imports по статусу (http_server_requests_seconds_count):"
promq 'sum by (status) (http_server_requests_seconds_count{uri="/imports"})'
check "ряды 409 и 503 для POST /imports есть с нулём ещё до первого такого ответа (панель «Errors — ответы POST /imports с ошибкой»)" bash -c \
  "docker compose -p $P exec -T prometheus promtool query instant http://localhost:9090 'count(http_server_requests_seconds_count{uri=\"/imports\",status=~\"409|503\"} == 0) == 2' 2>&1 | grep -q '=>'"
check "в основном Prometheus есть запросы /imports со статусами 200, 404 и 422" bash -c \
  "out=\$(docker compose -p $P exec -T prometheus promtool query instant http://localhost:9090 'count(count by (status) (http_server_requests_seconds_count{uri=\"/imports\",status=~\"200|404|422\"}))' 2>&1); echo \"\$out\" | grep -q '=> 3'"
say "таймер задания Spring Batch (его ряды даёт BatchObservabilityBeanPostProcessor из автонастройки actuator):"
promq 'sum by (spring_batch_job_status) (spring_batch_job_seconds_count{spring_batch_job_name="importProductJob"})'
check "таймер spring_batch_job_seconds_count считает завершённые задания" bash -c \
  "docker compose -p $P exec -T prometheus promtool query instant http://localhost:9090 'sum(spring_batch_job_seconds_count{spring_batch_job_status=\"COMPLETED\"}) > 0' 2>&1 | grep -q '=>'"
say "таймеры шагов (ряды loadStep и applyStep создаются при старте с нулём, задание 5):"
promq 'sum by (spring_batch_step_name, spring_batch_step_status) (spring_batch_step_seconds_count)'
check "есть ряды таймеров шагов loadStep и applyStep для COMPLETED и FAILED (4)" bash -c \
  "docker compose -p $P exec -T prometheus promtool query instant http://localhost:9090 'count(sum by (spring_batch_step_name, spring_batch_step_status) (spring_batch_step_seconds_count{spring_batch_step_name=~\"loadStep|applyStep\",spring_batch_step_status=~\"COMPLETED|FAILED\"})) == 4' 2>&1 | grep -q '=>'"

step "11. Сервис остановлен: клиент пишет ERROR со своим trace.id и выходит с кодом 2"
dc stop loader > /dev/null 2>&1
run_client 11 --no-deps client wh-01/2026-12-02_1.csv
check "клиент: код выхода 2" test "$CLIENT_CODE" = 2
S11_TRACE=$(trace_of logs/s11-client.jsonl)
wait_for 120 "строки клиента этой трассы в Elasticsearch (2), сервиса нет" in_es "$S11_TRACE" 2
j11() { jaeger_spans "$S11_TRACE" > logs/s11-jaeger.txt; [ "$(wc -l < logs/s11-jaeger.txt | tr -d ' ')" = 1 ] && grep -q '^import-client | POST /imports | .* | ERROR$' logs/s11-jaeger.txt; }
wait_for 60 "в Jaeger трасса сценария 11 — один спан клиента со статусом ERROR" j11
sed 's/^/    /' logs/s11-jaeger.txt
dc start loader > /dev/null 2>&1
dc up -d --wait loader > /dev/null 2>&1
say "loader снова: $(dc ps loader --format '{{.Status}}')"

# ---------------------------------------------------------------------------------------------------------------------
rand_hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }

step "12. Параметры пути: POST /imports;token=secret — в url.path только путь, данных клиента в логе нет"
T12=$(rand_hex 16)
CODE12=$(curl -s -o logs/s12-response.json -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
  -H "traceparent: 00-$T12-$(rand_hex 8)-01" --data '{"objectId":"wh-01/2026-11-30_1.csv"}' "$LOADER/imports;token=secret")
say "ответ: HTTP $CODE12 $(cat logs/s12-response.json)"
server_lines 12 "$T12"
check "HTTP 200, строки сервиса с trace.id запроса ($SERVER_LINES)" bash -c "[ $CODE12 = 200 ] && [ $SERVER_LINES -gt 0 ]"
check "во всех строках этой трассы url.path=/imports" test "$(grep -c '"url":{"path":"/imports"}' logs/s12-server.jsonl)" = "$SERVER_LINES"
wait_for 120 "строки этой трассы в Elasticsearch ($SERVER_LINES)" in_es "$T12" "$SERVER_LINES"

step "13. Обход пути через %2e%2e: HTTP 400 BAD_NAME, загрузка не начата — и для /imports, и для /pubsub/push"
run_client 13 client '%2e%2e/%2e%2e/tmp/wh-01/2026-11-30_1.csv'
check "клиент: код 1, HTTP 400, BAD_NAME" client_is 13 1 400 BAD_NAME
same_trace 13
check "у сервиса одна строка — отказ, файл не открывался" test "$SERVER_LINES" = 1
PUSH13=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
  --data '{"message":{"attributes":{"objectId":"%2e%2e/%2e%2e/tmp/wh-01/2026-11-30_1.csv"},"messageId":"m-dotdot"},"subscription":"s"}' \
  "$LOADER/pubsub/push")
check "push с тем же objectId: HTTP 400 ($PUSH13)" test "$PUSH13" = 400

step "14. Нет ответа за TIMEOUT_SECONDS: клиент выходит с кодом 3, а загрузка продолжается — её итог находится по trace.id"
[ -f data/generated/wh-big/2026-12-05_1.csv ] || bash scripts/generate-data.sh > /dev/null
say "файл на $(wc -l < data/generated/wh-big/2026-12-05_1.csv | tr -d ' ') строк, клиент ждёт 3 с"
run_client 14 -e TIMEOUT_SECONDS=3 client generated/wh-big/2026-12-05_1.csv
check "клиент: код выхода 3, ERROR «Нет ответа за 3 с … проверить по trace.id»" \
  bash -c "[ $CLIENT_CODE = 3 ] && grep -q 'Нет ответа за 3 с, загрузка могла продолжиться' logs/s14-client.jsonl"
T14=$(trace_of logs/s14-client.jsonl)
done14() { dc logs --no-log-prefix loader 2> /dev/null | grep "\"trace.id\":\"$T14\"" | grep -q 'Итог по файлу'; }
wait_for 300 "сервис закончил загрузку этой трассы и написал строку итога" done14
dc logs --no-log-prefix loader 2> /dev/null | grep "\"trace.id\":\"$T14\"" > logs/s14-server.jsonl
say "строки сервиса этой трассы — $(wc -l < logs/s14-server.jsonl | tr -d ' '), итог:"
grep 'Итог по файлу' logs/s14-server.jsonl | brief
check "итог загрузки, от которой клиент не дождался ответа, — COMPLETED" grep -q '"outcome":"COMPLETED"' logs/s14-server.jsonl
es14() { curl -s -XPOST "$ES/batch-*/_refresh" > /dev/null; [ "$(es_count "trace.id:$T14 AND import.outcome:COMPLETED")" = 1 ]; }
wait_for 120 "строка итога этой трассы в Elasticsearch" es14

step "15. Jaeger недоступен: клиент пишет WARN, что спан не отправлен, а загрузка и код выхода — как обычно"
run_client 15 -e OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=http://jaeger-missing:4318/v1/traces client wh-01/2026-11-30_1.csv
check "клиент: код 0, HTTP 200, ALREADY_LOADED" client_is 15 0 200 ALREADY_LOADED
warn15() { [ "$(grep -c '^{' logs/s15-client.jsonl)" = 3 ] && grep -q '"level":"WARN".*Спан клиента не отправлен в Jaeger' logs/s15-client.jsonl; }
check "третья строка клиента — WARN «Спан клиента не отправлен в Jaeger»" warn15
same_trace 15
T15=$TRACE
j15() { jaeger_spans "$T15" > logs/s15-jaeger.txt; grep -q '^batch-processing ' logs/s15-jaeger.txt; }
wait_for 60 "спаны сервиса этой трассы в Jaeger есть" j15
check "спана клиента этой трассы в Jaeger нет" bash -c "! grep -q '^import-client ' logs/s15-jaeger.txt"

step "16. Режим cli: тот же образ с профилем cli загружает файл при старте и выходит с кодом 0, строки задания — с trace.id и span.id"
# Отдельный контейнер сервиса app (SPRING_PROFILES_ACTIVE=cli, как в README); loader остаётся в режиме service.
docker rm -f "$P-cli-s16" > /dev/null 2>&1
dc --profile cli run -T --name "$P-cli-s16" app --inputFile=file:/data/wh-01/2026-12-02_1.csv 2> /dev/null > logs/s16-cli.jsonl
CLI_CODE=$?
T16=$(trace_of logs/s16-cli.jsonl)
CLI_LINES=$(grep -c '^{' logs/s16-cli.jsonl)
CLI_TRACED=$(grep -c "\"trace.id\":\"$T16\"" logs/s16-cli.jsonl)
say "контейнер app с профилем cli: код выхода $CLI_CODE, строк $CLI_LINES, из них с trace.id $CLI_TRACED:"
brief < logs/s16-cli.jsonl
check "код выхода 0" test "$CLI_CODE" = 0
cli_mode() { grep -q 'profile is active: .*cli' logs/s16-cli.jsonl && ! grep -q 'Tomcat started' logs/s16-cli.jsonl; }
check "профиль cli, веб-сервер не запускался" cli_mode
check "задание запущено при старте и завершилось: «Загрузка COMPLETED»" grep -q 'Загрузка COMPLETED' logs/s16-cli.jsonl
cli_traced() {
  grep "\"trace.id\":\"$T16\"" logs/s16-cli.jsonl | grep -q 'Старт загрузки' &&
    grep "\"trace.id\":\"$T16\"" logs/s16-cli.jsonl | grep -q 'Отчёт применён к остаткам' &&
    [ "$(grep "\"trace.id\":\"$T16\"" logs/s16-cli.jsonl | grep -c '"span.id":"[0-9a-f]\{16\}"')" = "$CLI_TRACED" ]
}
check "строки задания (старт, шаги, применение отчёта) — с trace.id ${T16:0:8}… и span.id: $CLI_TRACED" cli_traced
wait_for 120 "строки задания с этим trace.id в Elasticsearch ($CLI_TRACED)" in_es "$T16" "$CLI_TRACED"
j16() { jaeger_spans "$T16" > logs/s16-jaeger.txt; grep -q '| import-product-job | [0-9a-f]* | - |' logs/s16-jaeger.txt; }
wait_for 60 "трасса режима cli в Jaeger: задание — корень, под ним шаги" j16
sed 's/^/    /' logs/s16-jaeger.txt
CODE16=$(curl -s -o logs/s16-response.json -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
  --data '{"objectId":"wh-01/2026-12-02_1.csv"}' "$LOADER/imports")
check "loader по-прежнему в режиме service: POST /imports того же файла — HTTP $CODE16 ALREADY_LOADED" \
  bash -c "[ $CODE16 = 200 ] && grep -q ALREADY_LOADED logs/s16-response.json"

# ---------------------------------------------------------------------------------------------------------------------
step "Итог"
say "logstash --config.test_and_exit для конвейера стенда (отдельный контейнер, только каталог конвейера):"
LS_TEST=$(docker run --rm -e LS_JAVA_OPTS='-Xms256m -Xmx256m' -v "$(host_dir)/logstash/pipeline:/usr/share/logstash/pipeline:ro" \
  docker.elastic.co/logstash/logstash:9.6.0 logstash --config.test_and_exit -f /usr/share/logstash/pipeline/batch-logs.conf 2>&1)
echo "$LS_TEST" | grep -E 'Configuration OK|ERROR' | sed 's/^/    /'
check "конвейер Logstash: Configuration OK" grep -q 'Configuration OK' <<< "$LS_TEST"
JOB_ACTIVE=$(dc logs --no-log-prefix loader 2> /dev/null | grep -c 'spring.batch.job.active')
check "строк о spring.batch.job.active в логе сервиса за прогон — $JOB_ACTIVE" test "$JOB_ACTIVE" = 0
check "слова secret нет ни в выводе сервиса, ни в Elasticsearch (в том числе url.path:*secret*)" bash -c \
  "[ \$(docker compose -p $P logs --no-log-prefix loader 2>/dev/null | grep -c secret) = 0 ] && [ \"\$(printf 'secret OR url.path:*secret*' | curl -s --get '$ES/batch-*/_count' --data-urlencode 'q@-' | grep -o '\"count\":[0-9]*' | cut -d: -f2)\" = 0 ]"
say "память контейнеров стенда (docker stats --no-stream):"
docker stats --no-stream --format '    {{.Name}}: {{.MemUsage}} ({{.MemPerc}})' \
  $(docker ps -q --filter "label=com.docker.compose.project=$P" --filter "label=com.docker.compose.oneoff=False") | sort
say "состояние контейнеров в конце прогона: имя | сервис | статус | health | перезапусков | код выхода | OOMKilled | время запуска; снимок до сценариев — logs/state-before.txt"
container_state | tee logs/state-after.txt | sed 's/^/    /'
check "все контейнеры стенда работают и healthy; разовые es-setup и kibana-setup завершились с кодом 0" all_running
check "ни один контейнер не был убит нехваткой памяти (OOMKilled=false)" no_oom
check "ни один контейнер не перезапускался: RestartCount и время запуска те же, что до сценариев (loader исключён — его останавливает сценарий 11)" no_restarts
say "строк по сервисам и потокам за прогон:"
curl -s "$ES/batch-*/_search?size=0&filter_path=aggregations.s.buckets.key,aggregations.s.buckets.doc_count,aggregations.s.buckets.i.buckets" \
  -H 'Content-Type: application/json' \
  -d '{"aggs":{"s":{"terms":{"field":"service.name"},"aggs":{"i":{"terms":{"field":"_index"}}}}}}' | sed 's/^/    /'; echo
JSERVICES=$(curl -s "$JAEGER/api/v3/services")
say "сервисы в Jaeger: $JSERVICES (jaeger — собственные трассы Jaeger во встроенной конфигурации)"
check "в Jaeger есть сервисы batch-processing и import-client" bash -c "grep -q batch-processing <<< '$JSERVICES' && grep -q import-client <<< '$JSERVICES'"
JOPS=$(curl -s "$JAEGER/api/v3/operations?service=batch-processing" | grep -o '"name":"[^"]*"' | cut -d'"' -f4 | paste -sd, -)
say "спаны batch-processing в Jaeger: $JOPS"
check "спанов служебных путей (/ready, /actuator) в Jaeger нет, хотя проверка здоровья ходит на /ready каждые 2 с" bash -c "! grep -qE '/ready|/actuator' <<< '$JOPS'"
check "в batch-app нет WARN, ERROR и неуспешных итогов" test "$(es_count 'log.level:(WARN OR ERROR) OR event.outcome:failure' batch-app)" = 0
echo "S1_TRACE=$S1_TRACE S3_TRACE=$S3_TRACE S4_TRACE=$S4_TRACE S11_TRACE=$S11_TRACE" > logs/traces.env
say "trace.id для скриншотов Kibana — logs/traces.env"
ONEOFF=$(docker ps -aq --filter "label=com.docker.compose.project=$P" --filter "label=com.docker.compose.oneoff=True")
[ -n "$ONEOFF" ] && docker rm -f $ONEOFF > /dev/null 2>&1
say "разовые контейнеры прогона удалены: клиент (сценарии 1–15) и app профиля cli (сценарий 16)"

echo
echo "ИТОГ: проверок не прошло — $FAILS, прогон $(( ($(date +%s) - T0) / 60 )) мин"
exit $FAILS
