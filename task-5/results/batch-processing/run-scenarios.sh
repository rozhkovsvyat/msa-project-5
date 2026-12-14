#!/usr/bin/env bash
# Сценарии задания 5: метрики, тревоги, письма и логи на живом стенде.
#   cp .env.example .env
#   docker compose down -v && docker compose up -d --build     # чистый стенд: в окнах тревог нет старых загрузок
#   ./scripts/generate-data.sh
#   ./run-scenarios.sh 2>&1 | tee run-scenarios.log
# Нужны bash, curl, awk и Docker Compose. Проверено на Git Bash 5 (Windows 11) и Docker Compose v5.5.1.
# Прогон идёт около 32 минут: тревоги ждут свои окна (for, increase за 5 и 15 минут, group_interval Alertmanager),
# сценарий 10 ждёт два group_interval получателя batch-team.
# Метрики смотрим promtool в контейнере Prometheus, тревоги в Alertmanager — через его API, письма — через API Mailpit.
set -uo pipefail
export MSYS_NO_PATHCONV=1 # Git Bash на Windows не должен переписывать пути вида /data/...
cd "$(dirname "$0")"
eval "$(grep -E '^[A-Z_]+=' .env | tr -d '\r')"
FAILS=0
T0=$(date +%s)
LOADER=http://127.0.0.1:18080
AGENT=http://127.0.0.1:19091
PROM=http://127.0.0.1:19090
AM=http://127.0.0.1:19093
MAIL=http://127.0.0.1:18025
ES=http://127.0.0.1:19200
LS=http://127.0.0.1:19600
# То же выражение, что в тревоге ImportJobSlow: среднее время на 2 000 строк, только если за 15 минут прочитано ≥ 2 000 строк.
PER2000='(2000 * sum(increase(spring_batch_job_seconds_sum{spring_batch_job_name="importProductJob", spring_batch_job_status="COMPLETED"}[15m])) / sum(increase(import_rows_read_total[15m]))) and on () sum(increase(import_rows_read_total[15m])) >= 2000'

ok() { echo "  OK   $*"; }
fail() { echo "  FAIL $*"; FAILS=$((FAILS + 1)); }
check() { local desc=$1; shift; if "$@"; then ok "$desc"; else fail "$desc"; fi; }
say() { echo "  [$(date +%H:%M:%S)] $*"; }
step() { echo; echo "== $*"; }
sql() { docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" -At -c "$1"; }

# promq <PromQL> — мгновенный запрос к основному Prometheus, вывод promtool: ряд => значение.
promq() {
  docker compose exec -T prometheus promtool query instant http://localhost:9090 "$1" 2>&1 \
    | sed -E 's/ @\[[0-9.]+\]$//; s/^/    /'
}

# push <objectId> — push-запрос Pub/Sub о новом файле в сервис загрузки, как от подписки report-uploaded.
push() {
  local out
  out=$(curl -s -w ' | HTTP %{http_code}' -X POST "$LOADER/pubsub/push" -H 'Content-Type: application/json' \
    -d "{\"message\":{\"attributes\":{\"objectId\":\"$1\"},\"messageId\":\"m-$RANDOM$RANDOM\"},\"subscription\":\"projects/poc/subscriptions/report-uploaded\"}")
  say "push $1 → $out"
}

# Тревоги основного Prometheus: «имя состояние» по строке на тревогу (pending — ждёт for, firing — отправлена).
alert_states() {
  curl -s "$PROM/api/v1/alerts" | awk 'BEGIN { RS = "\\{\"labels\":" } NR > 1 {
      n = ""; s = "";
      if (match($0, /"alertname":"[^"]*"/)) n = substr($0, RSTART + 13, RLENGTH - 14);
      if (match($0, /"state":"[^"]*"/)) s = substr($0, RSTART + 9, RLENGTH - 10);
      print n, s }'
}
alert_is() { alert_states | grep -q "^$1 $2\$"; }
alert_gone() { ! alert_states | grep -q "^$1 "; }
# es_count <запрос Lucene> [поток] — число строк лога в Elasticsearch. Запрос идёт в curl через stdin: аргументы
# командной строки curl для Windows получает в кодировке ANSI, и кириллица в них ломается.
es_count() {
  printf '%s' "$1" | curl -s --get "$ES/${2:-batch-*}/_count" --data-urlencode 'q@-' | grep -o '"count":[0-9]*' | cut -d: -f2
}

# Письма в Mailpit: время, получатель, тема.
mails() {
  curl -s "$MAIL/api/v1/messages?limit=50" | awk 'BEGIN { RS = "\\{\"ID\":" } NR > 1 {
      to = ""; subj = ""; created = "";
      if (match($0, /"To":\[\{"Name":"[^"]*","Address":"[^"]*"/)) { s = substr($0, RSTART, RLENGTH); sub(/.*"Address":"/, "", s); sub(/"$/, "", s); to = s }
      if (match($0, /"Subject":"[^"]*"/)) { s = substr($0, RSTART + 11, RLENGTH - 12); subj = s }
      if (match($0, /"Created":"[^"]*"/)) { s = substr($0, RSTART + 11, RLENGTH - 12); created = substr(s, 12, 8) }
      printf "    %s UTC  %-26s %s\n", created, to, subj }'
}
mail_has() { mails | grep -Eq "$1"; }

# wait_for <секунд> <описание> <команда...> — ждать, пока команда не станет успешной, проверяя каждые 10 с.
wait_for() {
  local limit=$1 desc=$2 start=$SECONDS; shift 2
  while ! "$@"; do
    if (( SECONDS - start >= limit )); then fail "$desc — не дождались за $limit с"; return 1; fi
    sleep 10
  done
  ok "$desc — через $((SECONDS - start)) с"
}

# Тревоги в Alertmanager: имя, получатель, состояние (active или suppressed — подавлена правилом inhibit).
am_alerts() {
  curl -s "$AM/api/v2/alerts/groups" | awk 'BEGIN { RS = "\\{\"annotations\":" } NR > 1 {
      name = ""; state = ""; outcome = ""; recv = "";
      if (match($0, /"receivers":\[\{"name":"[^"]*"/)) { s = substr($0, RSTART, RLENGTH); sub(/.*"name":"/, "", s); sub(/"$/, "", s); recv = s }
      if (match($0, /"state":"[^"]*"/)) state = substr($0, RSTART + 9, RLENGTH - 10);
      if (match($0, /"alertname":"[^"]*"/)) name = substr($0, RSTART + 13, RLENGTH - 14);
      if (match($0, /"outcome":"[^"]*"/)) outcome = substr($0, RSTART + 11, RLENGTH - 12);
      if (name != "") printf "    %-16s %-14s получатель %-11s %s\n", name, outcome, recv, state }'
}
am_state_is() { am_alerts | grep -Eq "^ +$1 .* $2\$"; }

# ---------------------------------------------------------------------------------------------------------------------
step "1. Стенд: агент собирает метрики сервиса, основной Prometheus получает их по remote write"
# -a: видны и одноразовые es-setup и kibana-setup — у них должен быть «Exited (0)».
docker compose ps -a --format '    {{.Service}}: {{.Image}} — {{.Status}}' | sort
check "es-setup и kibana-setup завершились с кодом 0" bash -c "[ \"\$(docker compose ps -a --format '{{.Service}} {{.ExitCode}}' | grep -cE '^(es-setup|kibana-setup) 0\$')\" = 2 ]"
say "цели Prometheus-агента ($AGENT/targets):"
curl -s "$AGENT/api/v1/targets?state=active" | awk 'BEGIN { RS = "\\{\"discoveredLabels\":" } NR > 1 {
    u = ""; h = "";
    if (match($0, /"scrapeUrl":"[^"]*"/)) u = substr($0, RSTART + 13, RLENGTH - 14);
    if (match($0, /"health":"[^"]*"/)) h = substr($0, RSTART + 10, RLENGTH - 11);
    printf "    %-45s %s\n", u, h }'
check "агент собирает сервис загрузки (health up)" bash -c "curl -s '$AGENT/api/v1/targets' | grep -q '\"health\":\"up\"'"
say "в основном Prometheus ряды сервиса с меткой collector от агента:"
promq 'up{job="batch-processing"}'
promq 'count({job="batch-processing"})'  # сколько рядов сервиса пришло от агента
check "ряды сервиса пришли в основной Prometheus" bash -c "docker compose exec -T prometheus promtool query instant http://localhost:9090 'up{job=\"batch-processing\", collector=\"prometheus-agent\"} == 1' | grep -q '=>'"
say "правила тревог основного Prometheus:"
curl -s "$PROM/api/v1/rules" | grep -o '"name":"[A-Za-z]*","query"\|"health":"[a-z]*"' | sed 's/,"query"//' | paste - - | sed 's/^/    /'
say "до первой загрузки все исходы уже есть с нулём (иначе increase() не увидит первую ошибку):"
promq 'import_outcomes_total'
say "и ряды таймера Spring Batch для успешных и упавших заданий — тоже с нулём (иначе ImportJobSlow не увидит первое задание):"
promq 'spring_batch_job_seconds_count'
say "и ряды шагов loadStep и applyStep (иначе панель «Среднее время шагов» не увидит первый шаг):"
promq 'spring_batch_step_seconds_count'
check "до первой загрузки есть 4 ряда шагов с нулём" bash -c "docker compose exec -T prometheus promtool query instant http://localhost:9090 'count(spring_batch_step_seconds_count{job=\"batch-processing\"} == 0) == 4' | grep -q '=>'"

# ---------------------------------------------------------------------------------------------------------------------
step "2. Медленная загрузка: БД замедлена триггером (20 мс на строку промежуточной таблицы) → ImportJobSlow, warning"
sql "SET client_min_messages = warning;
     CREATE OR REPLACE FUNCTION demo_slow_staging() RETURNS trigger AS \$\$ BEGIN PERFORM pg_sleep(0.02); RETURN NEW; END \$\$ LANGUAGE plpgsql;
     DROP TRIGGER IF EXISTS demo_slow ON products_staging;
     CREATE TRIGGER demo_slow BEFORE INSERT ON products_staging FOR EACH ROW EXECUTE FUNCTION demo_slow_staging();" > /dev/null
say "триггер demo_slow создан"
push generated/wh-slow/2026-12-05_1.csv
sql "DROP TRIGGER demo_slow ON products_staging; DROP FUNCTION demo_slow_staging();" > /dev/null
say "триггер удалён"
sleep 20
say "Spring Batch записал задание в заранее созданный ряд — ряд успешных заданий по-прежнему один:"
promq 'spring_batch_job_seconds_count{spring_batch_job_status="COMPLETED"}'
check "ряд spring_batch_job_seconds_count успешных заданий один, в нём 1 задание" \
  bash -c "docker compose exec -T prometheus promtool query instant http://localhost:9090 'count(spring_batch_job_seconds_count{spring_batch_job_status=\"COMPLETED\"} == 1) == 1' | grep -q '=>'"
say "среднее время на 2 000 строк за 15 минут (тревога — больше 30 с):"
promq "$PER2000"
wait_for 90 "ImportJobSlow в состоянии pending (ждёт for: 5m)" alert_is ImportJobSlow pending
T_SLOW=$SECONDS

# ---------------------------------------------------------------------------------------------------------------------
step "3. Ошибки, которые сами не исправятся → ImportJobFailed, critical, письмо дежурному"
push generated/wh-bad/2026-12-05_1.csv            # 12 ошибочных строк при лимите 10 → DATA_ERROR, ответ 200
push wh-01/report.csv                   # путь не по соглашению → BAD_NAME, ответ 400
sleep 20
promq 'import_outcomes_total{outcome=~"COMPLETED|DATA_ERROR|BAD_NAME"}'
wait_for 120 "ImportJobFailed в состоянии firing (без for — с первой ошибки)" alert_is ImportJobFailed firing
promq 'ALERTS{alertname="ImportJobFailed"}'
wait_for 120 "письмо [FIRING] critical: ImportJobFailed пришло на oncall@" mail_has 'oncall@tradeware.local +\[FIRING:[0-9]+\] critical: ImportJobFailed'
say "тревоги в Alertmanager: обе ошибки — одна группа ImportJobFailed (group_by alertname, service), письма — дежурному:"
am_alerts
mails

# ---------------------------------------------------------------------------------------------------------------------
step "4. ImportJobSlow держится 5 минут (for) → firing, письмо команде, а не дежурному"
LEFT=$((420 - (SECONDS - T_SLOW))); (( LEFT < 60 )) && LEFT=60
wait_for $LEFT "ImportJobSlow в состоянии firing" alert_is ImportJobSlow firing
promq 'ALERTS{alertname="ImportJobSlow"}'
wait_for 150 "письмо [FIRING] warning: ImportJobSlow пришло на batch-team@" mail_has 'batch-team@tradeware.local +\[FIRING:1\] warning: ImportJobSlow'
am_alerts

# ---------------------------------------------------------------------------------------------------------------------
step "5. Новых ошибок нет 5 минут → ImportJobFailed решена; письма RESOLVED по ней нет (send_resolved: false)"
wait_for 420 "ImportJobFailed ушла из Prometheus" alert_gone ImportJobFailed
# group_interval получателя oncall-event — 1 минута: за 2 минуты письмо RESOLVED успело бы прийти, если бы отправлялось.
sleep 120
if mail_has 'oncall@tradeware.local +\[RESOLVED\] critical: ImportJobFailed'; then
  fail "письма [RESOLVED] critical: ImportJobFailed быть не должно (получатель oncall-event, send_resolved: false)"
else
  ok "письма [RESOLVED] critical: ImportJobFailed нет: тревога о событии, а остатки так и не исправлены (ADR-006)"
fi
say "письма по ImportJobFailed — только FIRING:"
mails | grep 'ImportJobFailed'
mails

# ---------------------------------------------------------------------------------------------------------------------
step "6. Сервис остановлен → LoaderDown, critical; ImportJobSlow того же сервиса подавлена (inhibit_rules)"
docker compose stop loader 2>&1 | sed 's/^/    /'
wait_for 180 "LoaderDown в состоянии firing (for: 1m)" alert_is LoaderDown firing
promq 'up{job="batch-processing"}'
wait_for 120 "письмо [FIRING] critical: LoaderDown" mail_has 'oncall@tradeware.local +\[FIRING:1\] critical: LoaderDown'
am_alerts
if alert_is ImportJobSlow firing; then
  check "ImportJobSlow в Alertmanager подавлена, пока сервис недоступен" am_state_is ImportJobSlow suppressed
fi
docker compose start loader 2>&1 | sed 's/^/    /'
wait_for 120 "сервис снова готов (healthcheck)" bash -c "docker compose ps loader | grep -q healthy"
wait_for 180 "LoaderDown ушла из Prometheus" alert_gone LoaderDown
wait_for 150 "письмо [RESOLVED] critical: LoaderDown" mail_has 'oncall@tradeware.local +\[RESOLVED\] critical: LoaderDown'

# ---------------------------------------------------------------------------------------------------------------------
step "7. Окно медленной загрузки прошло → ImportJobSlow решена; обычные загрузки и большой файл тревоги не дают"
wait_for 600 "ImportJobSlow ушла из Prometheus (окно 15 минут)" alert_gone ImportJobSlow
for i in 1 2 3 4 5 6; do push "generated/wh-perf-$i/2026-12-05_1.csv"; done
push wh-01/2026-11-30_1.csv
push generated/wh-big/2026-12-05_1.csv            # 400 000 строк: задание дольше 30 с, но на 2 000 строк — в норме
sleep 30
say "среднее время на 2 000 строк за 15 минут:"
promq "$PER2000"
promq 'histogram_quantile(0.95, sum by (le) (rate(spring_batch_job_seconds_bucket{spring_batch_job_status="COMPLETED"}[15m])))'
promq 'spring_batch_job_seconds_max'
check "большой файл шёл дольше 30 с (spring_batch_job_seconds_max > 30)" \
  bash -c "docker compose exec -T prometheus promtool query instant http://localhost:9090 'max(spring_batch_job_seconds_max{spring_batch_job_status=\"COMPLETED\"}) > 30' | grep -q '=>'"
check "ImportJobSlow не в pending и не в firing после обычных загрузок и большого файла" alert_gone ImportJobSlow
promq 'import_outcomes_total{outcome=~"COMPLETED|DATA_ERROR|BAD_NAME"}'
promq 'import_rows_read_total'
promq 'import_rows_applied_total'
promq 'import_rejected_lines_total'
say "последняя успешная загрузка склада, минут назад (как в панели: max_over_time за 7 дней — склад не пропадает после рестарта):"
promq '(time() - max by (warehouse) (max_over_time(import_last_success_timestamp_seconds[7d]))) / 60'
check "склад wh-slow (успех до рестарта в сценарии 6) по-прежнему виден" bash -c "docker compose exec -T prometheus promtool query instant http://localhost:9090 'max by (warehouse) (max_over_time(import_last_success_timestamp_seconds{warehouse=\"wh-slow\"}[7d]))' | grep -q '=>'"
wait_for 420 "письмо [RESOLVED] warning: ImportJobSlow" mail_has 'batch-team@tradeware.local +\[RESOLVED\] warning: ImportJobSlow'
say "все письма прогона:"
mails

# ---------------------------------------------------------------------------------------------------------------------
step "8. Логи: Filebeat → Logstash → Elasticsearch, раскладка по потокам и отсев DEBUG"
say "режим cli с DEBUG: в выводе контейнера строки DEBUG есть"
docker compose run -T --name msa5-task5-app-debug -e LOGGING_LEVEL_COM_EXAMPLE_BATCHPROCESSING=DEBUG app \
  --inputFile=file:/data/wh-02/2026-12-04_1.csv > /dev/null 2>&1
DEBUG_LINES=$(docker logs msa5-task5-app-debug 2>&1 | grep -c '"level":"DEBUG"')
TOTAL_LINES=$(docker logs msa5-task5-app-debug 2>&1 | grep -c '^{')
say "строк в выводе контейнера: $TOTAL_LINES, из них DEBUG: $DEBUG_LINES"
check "DEBUG в выводе контейнера есть" test "${DEBUG_LINES:-0}" -gt 0
debug_shipped() {
  curl -s -XPOST "$ES/batch-*/_refresh" > /dev/null
  [ "$(es_count 'container.name:msa5-task5-app-debug')" = "$((TOTAL_LINES - DEBUG_LINES))" ]
}
wait_for 90 "в Elasticsearch все строки контейнера, кроме DEBUG ($((TOTAL_LINES - DEBUG_LINES)) = $TOTAL_LINES − $DEBUG_LINES)" debug_shipped
check "DEBUG этого контейнера в Elasticsearch нет" test "$(es_count 'container.name:msa5-task5-app-debug AND log.level:DEBUG')" = 0
docker rm msa5-task5-app-debug > /dev/null
say "потоки данных, их индексы и политики хранения:"
curl -s "$ES/_data_stream/batch-*?filter_path=data_streams.name,data_streams.ilm_policy,data_streams.indices.index_name" | sed 's/^/    /'; echo
curl -s "$ES/_cat/indices/.ds-batch-*?h=index,docs.count,store.size&expand_wildcards=all&s=index" | sed 's/^/    /'
curl -s "$ES/.ds-batch-*/_ilm/explain?filter_path=indices.*.policy,indices.*.phase,indices.*.action" | sed 's/^/    /'; echo
say "уровни строк по потокам:"
curl -s "$ES/batch-*/_search?size=0&filter_path=aggregations.s.buckets.key,aggregations.s.buckets.l.buckets" -H 'Content-Type: application/json' \
  -d '{"aggs":{"s":{"terms":{"field":"_index"},"aggs":{"l":{"terms":{"field":"log.level"}}}}}}' | sed 's/^/    /'; echo
check "в batch-errors только WARN, ERROR и итоги неуспешных загрузок и заданий" \
  test "$(es_count 'NOT (log.level:(WARN OR ERROR) OR event.outcome:failure OR import.job_status:(FAILED OR STOPPED OR UNKNOWN OR ABANDONED))' batch-errors)" = 0
check "в batch-app нет WARN, ERROR и неуспешных итогов" test "$(es_count 'log.level:(WARN OR ERROR) OR event.outcome:failure' batch-app)" = 0
check "итог DATA_ERROR (уровень INFO) лежит в batch-errors — хранится 30 дней" test "$(es_count 'import.outcome:DATA_ERROR' batch-errors)" -ge 1
say "строка итога DATA_ERROR: поля import.* из MDC и пар ключ-значение, event.outcome и import.action — от Logstash:"
curl -s "$ES/batch-*/_search?q=import.outcome:DATA_ERROR&size=1&filter_path=hits.hits._index,hits.hits._source.import,hits.hits._source.event,hits.hits._source.log" | sed 's/^/    /'; echo
check "Logstash проставил event.outcome=failure и import.action для DATA_ERROR" \
  test "$(es_count 'import.outcome:DATA_ERROR AND event.outcome:failure AND import.action:*')" -ge 1
REJECTED_DB=$(sql "SELECT count(*) FROM products_rejected WHERE inputFile LIKE '%wh-bad/%'")
REJECTED_ES=$(es_count 'import.warehouse:wh-bad AND message:Отклонена' batch-errors)
say "отклонённых строк wh-bad: в products_rejected $REJECTED_DB, строк WARN «Отклонена строка» в batch-errors $REJECTED_ES"
check "каждая отклонённая строка видна в batch-errors" test "$REJECTED_ES" = "$REJECTED_DB"
say "статистика конвейера Logstash: пришло, прошло фильтры, отправлено (разница — отсеянные DEBUG):"
LS_STATS=$(curl -s "$LS/_node/stats/pipelines/batch-logs")  # filter_path API Logstash не поддерживает — берём нужное grep
echo "$LS_STATS" | grep -o '"batch-logs":{"events":{[^}]*}' | sed 's/^/    /'
echo "$LS_STATS" | grep -o '"queue":{.*"type":"[a-z_]*"' | grep -o '"type":"[a-z_]*"' | tail -1 | sed 's/^/    очередь: /'
echo "$LS_STATS" | grep -o '"name":"drop"[^}]*}[^}]*}[^}]*},"events":{[^}]*}' | grep -o '"events":{[^}]*}' | sed 's/^/    фильтр drop (DEBUG и TRACE): /'

say "разметка для задания 6: trace.id плоским ключом с точкой (так пишет Spring Boot 3.5), url.path и http.* вложенными объектами, labels.* — keyword"
CHECK_DOC='{"@timestamp":"'"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"'","message":"проверка разметки задания 6","log":{"level":"INFO"},
  "service":{"name":"mapping-check"},"trace.id":"0af7651916cd43dd8448eb211c80319c","span.id":"b7ad6b7169203331",
  "url":{"path":"/pubsub/push"},"http":{"request":{"method":"POST"},"response":{"status_code":200}},"labels":{"check":"task6-mapping"}}'
printf '%s' "$CHECK_DOC" | curl -s -XPOST "$ES/batch-app/_doc?refresh=true&filter_path=result,_index" -H 'Content-Type: application/json' --data-binary @- | sed 's/^/    /'; echo
curl -s "$ES/batch-app/_field_caps?fields=trace.id,span.id,url.path,http.request.method,http.response.status_code,labels.check&filter_path=fields.*.*.type" | sed 's/^/    /'; echo
check "поиск trace.id:0af7651916cd43dd8448eb211c80319c находит документ" test "$(es_count 'trace.id:0af7651916cd43dd8448eb211c80319c' batch-app)" = 1
check "поиск по url.path, http.request.method, http.response.status_code и labels.check находит его же" \
  test "$(es_count 'url.path:"/pubsub/push" AND http.request.method:POST AND http.response.status_code:200 AND labels.check:task6-mapping' batch-app)" = 1
check "типы полей: trace.id, url.path, labels.check — keyword, http.response.status_code — long" bash -c \
  "curl -s '$ES/batch-app/_field_caps?fields=trace.id,url.path,labels.check,http.response.status_code' | grep -q '\"trace.id\":{\"keyword\"' && curl -s '$ES/batch-app/_field_caps?fields=url.path' | grep -q '\"url.path\":{\"keyword\"' && curl -s '$ES/batch-app/_field_caps?fields=labels.check' | grep -q '\"labels.check\":{\"keyword\"' && curl -s '$ES/batch-app/_field_caps?fields=http.response.status_code' | grep -q '\"http.response.status_code\":{\"long\"'"
curl -s -XPOST "$ES/batch-app/_delete_by_query?refresh=true&q=service.name:mapping-check&filter_path=deleted" | sed 's/^/    проверочный документ удалён: /'; echo

# ---------------------------------------------------------------------------------------------------------------------
step "9. Ручной запуск из README: docker compose run --rm app — контейнер живёт секунды и сразу удаляется"
RUN_OUT=$(mktemp)
docker compose run --rm -T app --inputFile=file:/data/wh-01/2026-12-02_1.csv > "$RUN_OUT" 2>/dev/null
RUN_LINES=$(grep -c '^{' "$RUN_OUT")
rm -f "$RUN_OUT"
say "строк JSON в выводе контейнера: $RUN_LINES"
rm_shipped() {
  curl -s -XPOST "$ES/batch-*/_refresh" > /dev/null
  [ "$(es_count 'container.name:msa5-task5-app-run-*')" = "$RUN_LINES" ]
}
wait_for 90 "все $RUN_LINES строк удалённого контейнера дошли до Elasticsearch" rm_shipped
say "в Elasticsearch строк от контейнеров msa5-task5-app-run-*: $(es_count 'container.name:msa5-task5-app-run-*')"

# ---------------------------------------------------------------------------------------------------------------------
step "10. Alertmanager: приходит ли RESOLVED, если тревога решилась, пока её подавлял LoaderDown"
# Синтетические тревоги через API Alertmanager с отдельным service — свои группы, настоящие тревоги не задеты.
am_post() { # am_post <alertname> <severity> <endsAt>
  curl -s -XPOST "$AM/api/v2/alerts" -H 'Content-Type: application/json' -d "[{\"labels\":{\"alertname\":\"$1\",\"service\":\"inhibit-check\",\"severity\":\"$2\"},\"annotations\":{\"summary\":\"синтетическая проверка подавления\"},\"startsAt\":\"$START\",\"endsAt\":\"$3\"}]" > /dev/null
}
START=$(date -u +%Y-%m-%dT%H:%M:%SZ); LATER=$(date -u -d '+40 min' +%Y-%m-%dT%H:%M:%SZ)
am_post ImportJobSlow warning "$LATER"
wait_for 150 "письмо [FIRING:1] warning: ImportJobSlow (inhibit-check) — до подавления" mail_has 'batch-team@tradeware.local +\[FIRING:1\] warning: ImportJobSlow \(inhibit-check\)'
am_post LoaderDown critical "$LATER"
wait_for 60 "ImportJobSlow (inhibit-check) подавлена LoaderDown" am_state_is 'ImportJobSlow' suppressed
am_post ImportJobSlow warning "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
say "ImportJobSlow решена, пока подавлена; ждём group_interval получателя batch-team (5 мин) с запасом — 6 мин"
sleep 360
if mail_has 'batch-team@tradeware.local +\[RESOLVED\] warning: ImportJobSlow \(inhibit-check\)'; then
  say "НАБЛЮДЕНИЕ: письмо RESOLVED для подавленной тревоги пришло"
else
  say "НАБЛЮДЕНИЕ: письма RESOLVED для подавленной тревоги нет"
fi
am_post LoaderDown critical "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
wait_for 150 "письмо [RESOLVED] critical: LoaderDown (inhibit-check)" mail_has 'oncall@tradeware.local +\[RESOLVED\] critical: LoaderDown \(inhibit-check\)'
say "подавление снято; ждём ещё 6 мин — придёт ли RESOLVED для ImportJobSlow после снятия подавления"
sleep 360
if mail_has 'batch-team@tradeware.local +\[RESOLVED\] warning: ImportJobSlow \(inhibit-check\)'; then
  say "НАБЛЮДЕНИЕ: письмо RESOLVED для ImportJobSlow пришло после снятия подавления"
else
  say "НАБЛЮДЕНИЕ: письма RESOLVED для ImportJobSlow нет и после снятия подавления"
fi
mails | grep 'inhibit-check'

# ---------------------------------------------------------------------------------------------------------------------
step "11. Состояние стенда и память контейнеров"
docker compose ps -a --format '    {{.Service}}: {{.Status}}' | sort
docker stats --no-stream --format '    {{.Name}}: {{.MemUsage}} ({{.MemPerc}})' $(docker compose ps -q) | sort

echo
echo "ИТОГ: проверок не прошло — $FAILS, прогон $(( ($(date +%s) - T0) / 60 )) мин"
exit $FAILS
