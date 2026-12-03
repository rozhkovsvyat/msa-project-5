#!/usr/bin/env bash
# Сценарии POC задания 4. Перед запуском: docker compose build.
#   ./run-scenarios.sh        — чистая база (docker compose down -v) и все сценарии по порядку
#   ./run-scenarios.sh 6      — один сценарий на текущей базе
# Нужны bash, awk и Docker Compose v2. Логи приложения — в logs/, вывод — в run-scenarios.log:
#   ./run-scenarios.sh 2>&1 | tee run-scenarios.log
set -uo pipefail
export MSYS_NO_PATHCONV=1 # Git Bash на Windows не должен переписывать пути вида /data/...
cd "$(dirname "$0")"
mkdir -p logs
eval "$(grep -E '^[A-Z_]+=' .env | tr -d '\r')"
FAILS=0

ok() { echo "  OK   $*"; }
fail() { echo "  FAIL $*"; FAILS=$((FAILS + 1)); }
check() { local desc=$1; shift; if "$@"; then ok "$desc"; else fail "$desc"; fi; }
sql() { docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" -At -F '|' -c "$1"; }
show() { docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" -c "$1" | sed 's/^/    /'; }

# Строки приложения из лога, сокращённо: время, уровень, класс, сообщение.
app_lines() {
  grep -E '^[0-9-]+T[0-9:.]+Z +(INFO|WARN|ERROR|DEBUG) ' "logs/$1" \
    | grep -E ' (c\.e(xample)?\.b(atchprocessing)?\.|o\.s\.batch\.core\.step\.AbstractStep)' \
    | grep -v 'BatchProcessingApplication' \
    | sed -E 's/^[0-9-]+T([0-9:.]+)Z +([A-Z]+) +[0-9]+ --- \[[^]]*\] +([^ ]+) +: /    \1 \2 \3: /'
}

# run_app <лог> app [--inputFile=...] — одна загрузка в отдельном контейнере, код выхода приложения.
run_app() {
  local log=$1; shift
  docker compose run --rm -T -e SPRING_MAIN_BANNER_MODE=off "$@" > "logs/$log" 2>&1
  local rc=$?
  app_lines "$log"
  return $rc
}

# Пик памяти контейнера в МиБ по docker stats.
mem_mib() {
  docker stats --no-stream --format '{{.MemUsage}}' "$1" 2>/dev/null \
    | awk '{ v = $1; u = v; gsub(/[0-9.]/, "", u); gsub(/[A-Za-z]/, "", v);
             if (u == "GiB") v *= 1024; else if (u == "KiB") v /= 1024; printf "%d", v }'
}

# Загрузка CPU другими контейнерами Docker на этом хосте, в процентах одного ядра.
other_cpu() {
  docker stats --no-stream --format '{{.Name}} {{.CPUPerc}}' 2>/dev/null \
    | awk '$1 !~ /^msa5-task4-/ { gsub(/%/, "", $2); s += $2 } END { printf "%d", s }'
}

# quiet_host — перед замером времени ждать до 20 мин, пока другие контейнеры занимают меньше двух ядер.
quiet_host() {
  local load
  for _ in $(seq 120); do
    load=$(other_cpu); [ "$load" -lt 200 ] && break
    sleep 10
  done
  echo "  Другие контейнеры Docker на хосте перед замером: $load % одного ядра"
}

# start_bg <имя> <файл> — загрузка в фоне в именованном контейнере.
start_bg() {
  docker rm -f "$1" > /dev/null 2>&1
  docker compose run -d --name "$1" -e SPRING_MAIN_BANNER_MODE=off app --inputFile="$2" > /dev/null 2>&1
}

# finish_bg <имя> <лог> — дождаться выхода, сохранить лог; RC — код выхода, PEAK — пик памяти, WALL_MS — время контейнера.
finish_bg() {
  local m
  PEAK=0
  while [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; do
    m=$(mem_mib "$1"); [ -n "$m" ] && [ "$m" -gt "$PEAK" ] && PEAK=$m
    sleep 1
  done
  docker logs "$1" > "logs/$2" 2>&1
  RC=$(docker inspect -f '{{.State.ExitCode}}' "$1")
  WALL_MS=$(sql "SELECT round(extract(epoch FROM timestamptz '$(docker inspect -f '{{.State.FinishedAt}}' "$1")'
                 - timestamptz '$(docker inspect -f '{{.State.StartedAt}}' "$1")') * 1000)")
  docker rm "$1" > /dev/null
}

# wait_rows <первый id> <последний id> <сколько> — ждать, пока загрузка зафиксирует столько строк.
wait_rows() {
  for _ in $(seq 600); do
    [ "$(sql "SELECT count(*) FROM products WHERE productId BETWEEN $1 AND $2")" -ge "$3" ] && return 0
    sleep 0.2
  done
  return 1
}

rows() { sql "SELECT count(*) FROM products WHERE productId BETWEEN $1 AND $2"; }

# Запуски файла: экземпляр, версия, статус и счётчики шага.
steps_of() {
  show "SELECT e.job_execution_id AS run, e.job_instance_id AS instance, left(v.parameter_value, 14) AS version,
               e.status, s.read_count AS read, s.write_count AS written,
               s.read_skip_count + s.process_skip_count AS skipped, s.commit_count AS commits,
               s.rollback_count AS rollbacks, round(extract(epoch FROM e.end_time - e.start_time) * 1000) AS ms
        FROM batch_job_execution e
        JOIN batch_step_execution s USING (job_execution_id)
        JOIN batch_job_execution_params p USING (job_execution_id)
        JOIN batch_job_execution_params v ON v.job_execution_id = e.job_execution_id AND v.parameter_name = 'fileVersion'
        WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1'
        ORDER BY 1"
}

last_read() {
  sql "SELECT s.read_count FROM batch_step_execution s JOIN batch_job_execution_params p USING (job_execution_id)
       WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1' ORDER BY s.step_execution_id DESC LIMIT 1"
}

# Пересекались ли по времени запуски одного экземпляра задания (не должны).
overlapping_runs() {
  sql "SELECT count(*) FROM batch_job_execution a JOIN batch_job_execution b
         ON a.job_instance_id = b.job_instance_id AND a.job_execution_id < b.job_execution_id
        AND a.start_time < coalesce(b.end_time, now()) AND b.start_time < coalesce(a.end_time, now())
       JOIN batch_job_execution_params p ON p.job_execution_id = a.job_execution_id
        AND p.parameter_name = 'inputFile' AND p.parameter_value = '$1'"
}

scenario1() {
  echo; echo "== 1. docker compose up: product-data.csv из шаблона → признак лояльности из loyality_data → products"
  echo "  До первого запуска приложения таблицы создал PostgreSQL по schema-all.sql:"
  echo "  \$ docker compose exec postgresdb psql -c '\\dt'"
  show '\dt'
  show "SELECT count(*) AS products_rows FROM products"
  show "SELECT * FROM loyality_data ORDER BY productSku"
  echo "  \$ APP_LOG_LEVEL=DEBUG docker compose up -d app"
  APP_LOG_LEVEL=DEBUG docker compose up -d app > /dev/null 2>&1
  local id; id=$(docker compose ps -a -q app)
  while [ "$(docker inspect -f '{{.State.Running}}' "$id")" = true ]; do sleep 0.5; done
  local rc; rc=$(docker inspect -f '{{.State.ExitCode}}' "$id")
  docker compose logs --no-log-prefix app > logs/s1.log 2>&1
  echo "  \$ docker compose logs app   # здесь сокращено до времени, уровня, класса и сообщения, полный лог — logs/s1.log"
  app_lines s1.log
  check "код выхода 0" [ "$rc" = 0 ]
  echo "  После загрузки:"
  show "SELECT * FROM products ORDER BY productId"
  check "в products 5 строк" [ "$(sql 'SELECT count(*) FROM products')" = 5 ]
  check "SKU 20001, 30001, 50001: Loyality_off из файла заменён на Loyality_on из справочника" \
    [ "$(sql "SELECT count(*) FROM products WHERE productSku IN (20001, 30001, 50001) AND productData = 'Loyality_on'")" = 3 ]
  echo "  \$ docker compose ps -a"
  docker compose ps -a --format 'table {{.Name}}\t{{.Image}}\t{{.Status}}' | sed 's/^/    /'
}

scenario2() {
  echo; echo "== 2. Повторный запуск с тем же файлом"
  local before; before=$(sql "SELECT count(*) FROM batch_job_execution")
  run_app s2.log app; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  check "в логе: эта версия файла уже загружена" grep -q 'уже загружен успешно' logs/s2.log
  check "новых запусков в JobRepository нет" [ "$(sql "SELECT count(*) FROM batch_job_execution")" = "$before" ]
  check "в products по-прежнему 5 строк" [ "$(sql 'SELECT count(*) FROM products')" = 5 ]
}

scenario3() {
  echo; echo "== 3. Отчёт склада за следующий день: те же товары с новыми остатками и новый товар"
  run_app s3.log app --inputFile=file:/data/report-2026-12-04.csv; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  show "SELECT * FROM products ORDER BY productId"
  check "остаток hammer обновлён: 45 → 30, upsert без ошибки ключа" [ "$(sql 'SELECT productAmount FROM products WHERE productId = 1')" = 30 ]
  check "добавлен brick, в products 6 строк" [ "$(sql 'SELECT count(*) FROM products')" = 6 ]
}

scenario4() {
  echo; echo "== 4. Отчёт с ошибками: 4 верные строки и 5 ошибочных при лимите 10"
  local f=file:/data/report-with-errors.csv
  run_app s4.log app --inputFile=$f; local rc=$?
  check "код выхода 0, загрузка COMPLETED" [ $rc -eq 0 ]
  check "загружены 4 верные строки" [ "$(sql 'SELECT count(*) FROM products WHERE productId BETWEEN 11 AND 19')" = 4 ]
  show "SELECT lineNumber AS line, rawLine, reason, jobExecutionId AS run FROM products_rejected WHERE inputFile = '$f' ORDER BY lineNumber"
  check "5 отклонённых строк с номером и исходным текстом" \
    [ "$(sql "SELECT count(*) FROM products_rejected WHERE inputFile = '$f' AND lineNumber IS NOT NULL AND rawLine NOT LIKE 'Product[%'")" = 5 ]
  steps_of $f
  check "ошибки проверки не откатывают чанк: откатов 0" \
    [ "$(sql "SELECT s.rollback_count FROM batch_step_execution s JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value = '$f'")" = 0 ]
}

scenario5() {
  echo; echo "== 5. Ошибок больше лимита: файл 10 000 строк, в строках 7001–7012 остаток не число. Затем исправленный файл по тому же пути"
  local f=file:/data/generated/warehouse-10000.csv
  run_app s5a.log app --inputFile=$f; local rc=$?
  check "загрузка остановлена, код выхода 1: ошибка данных" [ $rc -eq 1 ]
  check "до остановки зафиксированы 14 чанков по 500: 7 000 строк" [ "$(rows 100001 110000)" = 7000 ]
  show "SELECT lineNumber AS line, rawLine, reason, jobExecutionId AS run FROM products_rejected WHERE inputFile = '$f' ORDER BY lineNumber"
  check "в products_rejected строки 7001–7011, хотя чанк с ними откатился" \
    [ "$(sql "SELECT count(*) FROM products_rejected WHERE inputFile = '$f' AND lineNumber BETWEEN 7001 AND 7011")" = 11 ]
  echo "  Склад исправил файл и загрузил его под тем же именем:"
  ./scripts/generate-data.sh fix-10000 | sed 's/^/  /'
  run_app s5b.log app --inputFile=$f; rc=$?
  check "исправленный файл загружен, код выхода 0" [ $rc -eq 0 ]
  check "это новая версия файла и новый экземпляр задания" \
    [ "$(sql "SELECT count(DISTINCT e.job_instance_id) FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value = '$f'")" = 2 ]
  check "новая версия прочитана с первой строки: прочитано 10 000" [ "$(last_read $f)" = 10000 ]
  check "в products все 10 000 строк файла" [ "$(rows 100001 110000)" = 10000 ]
  steps_of $f
}

scenario6() {
  echo; echo "== 6. Временная ошибка БД: другая транзакция держит строку hammer, загрузка ждёт и повторяет чанк"
  docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" \
    -c "BEGIN; UPDATE products SET productAmount = productAmount WHERE productId = 1; SELECT pg_sleep(60); COMMIT;" \
    > logs/s6-lock.log 2>&1 &
  local lock_pid=$!
  sleep 2
  run_app s6.log app --inputFile=file:/data/report-2026-12-05.csv &
  local app_pid=$!
  # Ждём, пока вставка загрузки встанет за блокировкой, и даём первой попытке упасть по lock_timeout (2 с).
  for _ in $(seq 240); do
    [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%INSERT INTO products%'")" != 0 ] && break
    sleep 0.25
  done
  sleep 2.5
  local cancelled
  cancelled=$(sql "SELECT count(*) FROM (SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(60)%' AND pid <> pg_backend_pid()) c")
  echo "  Первая попытка упала по lock_timeout, транзакция с блокировкой отменена (сеансов: $cancelled). Лог загрузки:"
  wait $lock_pid
  wait $app_pid; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  check "в логе временная ошибка, затем пауза после отката" \
    awk '/Временная ошибка БД, попытка 1/ { e = NR } /Чанк откатан, блокировки сняты/ { if (e && NR > e) p = 1 } END { exit !p }' logs/s6.log
  check "после повтора остаток hammer = 28" [ "$(sql 'SELECT productAmount FROM products WHERE productId = 1')" = 28 ]
  steps_of file:/data/report-2026-12-05.csv
}

scenario7() {
  echo; echo "== 7. Жёсткое прерывание: docker kill посреди файла на 100 000 строк, затем повторные запуски"
  local f=file:/data/generated/kill-100000.csv name=msa5-task4-kill
  start_bg $name $f
  wait_rows 2000001 2100000 30000
  docker kill $name > /dev/null; docker logs $name > logs/s7a.log 2>&1; docker rm $name > /dev/null
  local done_rows; done_rows=$(rows 2000001 2100000)
  echo "  docker kill (SIGKILL) после $done_rows зафиксированных строк. Запуск остался в JobRepository:"
  steps_of $f
  echo "  Сразу повторный запуск:"
  run_app s7b.log app --inputFile=$f; local rc=$?
  check "код выхода 2: запуск ещё считается живым, загрузку не трогаем" [ $rc -eq 2 ]
  echo "  Ждём порог прерванного запуска: 60 с без фиксаций"
  for _ in $(seq 120); do
    [ "$(sql "SELECT extract(epoch FROM localtimestamp - max(s.last_updated))::int > 61 FROM batch_step_execution s
              JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value = '$f'")" = t ] && break
    sleep 1
  done
  run_app s7c.log app --inputFile=$f; rc=$?
  check "код выхода 0: прерванный запуск помечен FAILED, загрузка продолжена" [ $rc -eq 0 ]
  check "продолжение с последнего коммита: прочитано 100 000 − $done_rows" [ "$(last_read $f)" = $((100000 - done_rows)) ]
  check "в products все 100 000 строк файла" [ "$(rows 2000001 2100000)" = 100000 ]
  steps_of $f
}

scenario8() {
  echo; echo "== 8. Остановка контейнера: docker stop (SIGTERM) посреди файла на 100 000 строк"
  local f=file:/data/generated/stop-100000.csv name=msa5-task4-stop
  start_bg $name $f
  wait_rows 2100001 2200000 30000
  docker stop -t 20 $name > /dev/null
  docker logs $name > logs/s8a.log 2>&1
  local rc; rc=$(docker inspect -f '{{.State.ExitCode}}' $name); docker rm $name > /dev/null
  app_lines s8a.log | grep -E 'Остановка|остановлены|Загрузка|Итог'
  local done_rows; done_rows=$(rows 2100001 2200000)
  check "загрузка остановилась на границе чанка со статусом STOPPED" \
    [ "$(sql "SELECT e.status FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value = '$f' ORDER BY 1 DESC LIMIT 1")" = STOPPED ]
  echo "  Код выхода контейнера $rc (SIGTERM), зафиксировано $done_rows строк. Повторный запуск:"
  run_app s8b.log app --inputFile=$f; rc=$?
  check "код выхода 0, без ожидания порога" [ $rc -eq 0 ]
  check "продолжение с последнего коммита: прочитано 100 000 − $done_rows" [ "$(last_read $f)" = $((100000 - done_rows)) ]
  check "в products все 100 000 строк файла" [ "$(rows 2100001 2200000)" = 100000 ]
  steps_of $f
}

scenario9() {
  echo; echo "== 9. Обрыв соединения с БД: pg_terminate_backend для всех соединений загрузки посреди файла"
  local f=file:/data/generated/conn-100000.csv name=msa5-task4-conn
  start_bg $name $f
  wait_rows 2200001 2300000 30000
  local killed
  killed=$(sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = 'batch-processing'")
  finish_bg $name s9a.log
  app_lines s9a.log | grep -E 'ERROR|Загрузка|Итог'
  local done_rows; done_rows=$(rows 2200001 2300000)
  check "соединения закрыты ($killed), загрузка остановлена, код выхода 3: сбой инфраструктуры" [ "$RC" = 3 ]
  steps_of $f
  echo "  Зафиксировано $done_rows строк. Повторный запуск:"
  run_app s9b.log app --inputFile=$f; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  check "продолжение с последнего коммита: прочитано 100 000 − $done_rows" [ "$(last_read $f)" = $((100000 - done_rows)) ]
  check "в products все 100 000 строк файла" [ "$(rows 2200001 2300000)" = 100000 ]
  steps_of $f
}

# push <файл>... — push-запросы Pub/Sub в сервис, все одновременно; печатает «HTTP-код файл».
push() {
  local body=""
  for obj in "$@"; do
    body+="curl -s -o /dev/null -w '%{http_code} $obj\n' -X POST -H 'Content-Type: application/json' "
    body+="-d '{\"message\":{\"attributes\":{\"bucketId\":\"reports\",\"objectId\":\"$obj\",\"eventType\":\"OBJECT_FINALIZE\"},\"messageId\":\"$obj\"},\"subscription\":\"report-uploaded-push\"}' "
    body+="http://localhost:8080/pubsub/push & "
  done
  docker compose --profile service exec -T loader bash -c "$body wait" | sort
}

scenario10() {
  echo; echo "== 10. Режим service (как Cloud Run): push-запросы Pub/Sub, 1 vCPU, 512 МиБ, до 20 загрузок одновременно"
  docker compose --profile service up -d --wait loader > /dev/null 2>&1
  echo "  \$ docker compose --profile service ps -a"
  docker compose --profile service ps -a --format 'table {{.Name}}\t{{.Image}}\t{{.Status}}' | sed 's/^/    /'
  docker compose --profile service logs --no-log-prefix loader 2>/dev/null | grep -o 'Режим service.*' | sed 's/^/    /'

  quiet_host
  echo "  20 файлов по 2 000 строк — 20 push-запросов одновременно:"
  local files=() i; for i in $(seq -w 1 20); do files+=("generated/parallel-2000-$i.csv"); done
  rm -f logs/s10-samples.txt; touch logs/s10-sampling
  ( while [ -f logs/s10-sampling ]; do
      echo "$(mem_mib msa5-task4-loader-1) $(sql "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'batch-processing'")" >> logs/s10-samples.txt
      sleep 0.5
    done ) &
  local sampler=$!
  push "${files[@]}" > logs/s10-codes.txt
  rm -f logs/s10-sampling; wait $sampler
  sed 's/^/    /' logs/s10-codes.txt
  check "все 20 ответов HTTP 200" [ "$(grep -c '^200 ' logs/s10-codes.txt)" = 20 ]
  echo "  Начало и конец каждой загрузки, мс от первого старта:"
  local runs="SELECT e.job_execution_id AS run, substring(p.parameter_value from 'parallel-2000-[0-9]+') AS file, e.status,
                     e.start_time, e.end_time FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id)
              WHERE p.parameter_name = 'inputFile' AND p.parameter_value LIKE 'file:/data/generated/parallel-2000-%'"
  show "WITH r AS ($runs), t0 AS (SELECT min(start_time) AS t FROM r)
        SELECT run, file, status, round(extract(epoch FROM start_time - t) * 1000) AS start_ms,
               round(extract(epoch FROM end_time - t) * 1000) AS end_ms,
               round(extract(epoch FROM end_time - start_time) * 1000) AS ms,
               (SELECT count(*) FROM r r2 WHERE r2.start_time <= r.start_time AND r2.end_time > r.start_time) AS running_at_start
        FROM r, t0 ORDER BY start_time"
  local peak_runs; peak_runs=$(sql "WITH r AS ($runs) SELECT max((SELECT count(*) FROM r r2 WHERE r2.start_time <= r.start_time AND r2.end_time > r.start_time)) FROM r")
  check "все 20 загрузок COMPLETED" [ "$(sql "WITH r AS ($runs) SELECT count(*) FROM r WHERE status = 'COMPLETED'")" = 20 ]
  check "в пике одновременно шло $peak_runs загрузок из 20" [ "$peak_runs" -ge 18 ]
  check "каждая загрузка 2 000 строк короче 30 с" [ "$(sql "WITH r AS ($runs) SELECT count(*) FROM r WHERE end_time - start_time < interval '30 seconds'")" = 20 ]
  local conflicts; conflicts=$(docker compose --profile service logs loader 2>/dev/null | grep -c 'пересеклось с параллельным запуском')
  echo "  Конфликтов SERIALIZABLE при создании запусков, повторены: $conflicts"
  echo "  Пик памяти сервиса $(awk '{ if ($1 > m) m = $1 } END { print m }' logs/s10-samples.txt) МиБ при лимите 512 МиБ," \
       "пик соединений загрузки с БД $(awk '{ if ($2 > m) m = $2 } END { print m }' logs/s10-samples.txt)"
  echo "  Другие контейнеры Docker на хосте после замера: $(other_cpu) % одного ядра"

  # Прерванная загрузка идёт в отдельном контейнере cli, чтобы не трогать пул соединений сервиса.
  race "после обрыва соединения (статус UNKNOWN)" race-conn-20000 400001 conn
  race "после SIGTERM (статус STOPPED)" race-stop-20000 420001 stop
  docker compose --profile service logs --no-log-prefix loader > logs/s10-loader.log 2>&1
  echo; echo "  Лог сервиса по перезапускам (полный — logs/s10-loader.log):"
  app_lines s10-loader.log | grep -E 'race-' | grep -E 'Итог|прерван|UNKNOWN|пересеклось|загружает'
  docker compose --profile service stop loader > /dev/null 2>&1
}

# race <описание> <файл без .csv> <первый id> conn|stop — два одновременных перезапуска одной прерванной загрузки
# (повторная доставка Pub/Sub и ручной запуск).
race() {
  local f=file:/data/generated/$2.csv name=msa5-task4-race first=$3 last=$(($3 + 19999)) ip killed
  echo; echo "  Два одновременных перезапуска одной прерванной загрузки $1:"
  start_bg $name $f
  wait_rows $first $last 5000
  if [ "$4" = conn ]; then
    ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $name)
    killed=$(sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE client_addr = '$ip'")
    echo "    загрузка в контейнере cli, закрыто соединений: $killed"
  else
    docker stop -t 20 $name > /dev/null
    echo "    загрузка в контейнере cli, docker stop"
  fi
  finish_bg $name "s10-$2-first.log"
  echo "    код выхода $RC, зафиксировано $(rows $first $last) строк, статус запуска:" \
       "$(sql "SELECT e.status FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value = '$f' ORDER BY 1 DESC LIMIT 1")"
  echo "    два push-запроса одного файла одновременно:"
  push "generated/$2.csv" "generated/$2.csv" | sed 's/^/    /' | tee "logs/s10-$2.txt"
  check "загрузку продолжил один запрос, второй получил 409: ответы 200 и 409" \
    [ "$(awk '{ print $1 }' "logs/s10-$2.txt" | sort | tr '\n' ' ')" = "200 409 " ]
  check "запуски одной версии файла не пересекались по времени" [ "$(overlapping_runs $f)" = 0 ]
  check "в products все 20 000 строк файла" [ "$(rows $first $last)" = 20000 ]
  steps_of $f
}

scenario11() {
  echo; echo "== 11. Производительность и память в режиме cli: файл 2 000 строк и суточный объём 400 000 строк одним файлом"
  quiet_host
  start_bg msa5-task4-perf2000 file:/data/generated/perf-2000.csv
  finish_bg msa5-task4-perf2000 s11-2000.log
  check "2 000 строк загружены, код выхода 0" [ "$RC" = 0 ]
  local job_ms; job_ms=$(grep -oE 'Загрузка COMPLETED.* ([0-9]+) мс' logs/s11-2000.log | grep -oE '[0-9]+ мс$')
  echo "  2 000 строк: задание $job_ms, контейнер со стартом JVM $WALL_MS мс, пик памяти $PEAK МиБ"
  app_lines s11-2000.log | grep -E 'Время шага'
  check "2 000 строк вместе со стартом контейнера быстрее 30 с" [ "$WALL_MS" -lt 30000 ]

  quiet_host
  start_bg msa5-task4-perf400k file:/data/generated/perf-400000.csv
  finish_bg msa5-task4-perf400k s11-400000.log
  app_lines s11-400000.log | grep -E 'Загрузка|Время шага'
  check "400 000 строк загружены, код выхода 0" [ "$RC" = 0 ]
  echo "  400 000 строк: контейнер $WALL_MS мс, пик памяти $PEAK МиБ при лимите 512 МиБ"
  echo "  Другие контейнеры Docker на хосте после замера: $(other_cpu) % одного ядра"
  steps_of file:/data/generated/perf-400000.csv
}

echo "Прогон $(date '+%Y-%m-%d %H:%M:%S %z'), $(docker compose version)"
if [[ $# -gt 0 ]]; then
  "scenario$1"
else
  docker compose --profile service down -v > /dev/null 2>&1
  docker compose up -d --wait postgresdb 2>&1 | tail -1
  echo "Генерация файлов:"; ./scripts/generate-data.sh
  for n in 1 2 3 4 5 6 7 8 9 10 11; do "scenario$n"; done
fi
echo
if [ $FAILS -eq 0 ]; then echo "ИТОГ: все проверки OK"; else echo "ИТОГ: проверок с ошибкой — $FAILS"; fi
exit $FAILS
