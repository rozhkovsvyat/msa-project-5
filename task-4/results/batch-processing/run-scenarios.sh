#!/usr/bin/env bash
# Сценарии POC задания 4. Перед запуском: ./gradlew build и docker compose build.
#   ./run-scenarios.sh      — чистая база (docker compose down -v) и все сценарии по порядку
#   ./run-scenarios.sh 6    — один сценарий на текущей базе
# Нужны bash, awk и docker compose. Полные логи приложения — в logs/.
set -uo pipefail
export MSYS_NO_PATHCONV=1 # Git Bash на Windows не должен переписывать пути вида /data/...
cd "$(dirname "$0")"
mkdir -p logs
FAILS=0

ok() { echo "  OK   $*"; }
fail() { echo "  FAIL $*"; FAILS=$((FAILS + 1)); }
check() { local desc=$1; shift; if "$@"; then ok "$desc"; else fail "$desc"; fi; }
sql() { docker compose exec -T postgresdb psql -U postgres -d productsdb -At -F '|' -c "$1"; }
show() { docker compose exec -T postgresdb psql -U postgres -d productsdb -c "$1" | sed 's/^/    /'; }

# Строки приложения из лога, коротко: время, уровень, класс, сообщение.
app_lines() {
  grep -E '^[0-9-]+T[0-9:.]+Z +(INFO|WARN|ERROR|DEBUG) ' "logs/$1" \
    | grep -E ' (c\.e\.b\.|c\.e\.batchprocessing\.|o\.s\.batch\.core\.step\.AbstractStep)' \
    | sed -E 's/^[0-9-]+T([0-9:.]+)Z +([A-Z]+) +[0-9]+ --- \[[^]]*\] +([^ ]+) +: /    \1 \2 \3: /'
}

# run_app <лог> [-e ...] app [--inputFile=...] — одна загрузка в отдельном контейнере, код выхода приложения.
run_app() {
  local log=$1; shift
  docker compose run --rm -T -e SPRING_MAIN_BANNER_MODE=off "$@" > "logs/$log" 2>&1
  local rc=$?
  app_lines "$log"
  return $rc
}

steps_of() {
  show "SELECT e.job_execution_id AS run, e.status, s.read_count AS read, s.write_count AS written,
               s.read_skip_count + s.process_skip_count AS skipped, s.commit_count AS commits,
               s.rollback_count AS rollbacks, round(extract(epoch FROM e.end_time - e.start_time) * 1000) AS ms
        FROM batch_job_execution e
        JOIN batch_step_execution s USING (job_execution_id)
        JOIN batch_job_execution_params p USING (job_execution_id)
        WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1'
        ORDER BY 1"
}

scenario1() {
  echo; echo "== 1. Загрузка product-data.csv из шаблона: файл → данные лояльности из loyality_data → products"
  echo "  До загрузки:"
  show "SELECT count(*) AS products_rows FROM products"
  show "SELECT * FROM loyality_data ORDER BY productSku"
  echo "  \$ APP_LOG_LEVEL=DEBUG docker compose up -d app && docker compose wait app && docker compose logs app"
  APP_LOG_LEVEL=DEBUG docker compose up -d app > /dev/null 2>&1
  docker compose wait app > /dev/null 2>&1
  local rc; rc=$(docker inspect -f '{{.State.ExitCode}}' "$(docker compose ps -a -q app)")
  docker compose logs --no-log-prefix app > logs/s1.log 2>&1
  app_lines s1.log
  check "код выхода 0" [ "$rc" = 0 ]
  echo "  После загрузки:"
  show "SELECT * FROM products ORDER BY productId"
  check "в products 5 строк" [ "$(sql 'SELECT count(*) FROM products')" = 5 ]
  check "SKU 20001, 30001, 50001: Loyality_off из файла заменён на Loyality_on из справочника" \
    [ "$(sql "SELECT count(*) FROM products WHERE productSku IN (20001, 30001, 50001) AND productData = 'Loyality_on'")" = 3 ]
}

scenario2() {
  echo; echo "== 2. Повторный запуск с тем же файлом"
  local before; before=$(sql "SELECT count(*) FROM batch_job_execution")
  run_app s2.log app; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  check "в логе: файл уже загружен успешно" grep -q 'уже загружен успешно' logs/s2.log
  check "новых запусков в JobRepository нет" [ "$(sql "SELECT count(*) FROM batch_job_execution")" = "$before" ]
  check "в products по-прежнему 5 строк" [ "$(sql 'SELECT count(*) FROM products')" = 5 ]
}

scenario3() {
  echo; echo "== 3. Новый отчёт склада за следующий день: те же товары с новыми остатками и новый товар"
  run_app s3.log app --inputFile=file:/data/report-2026-12-04.csv; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  show "SELECT * FROM products ORDER BY productId"
  check "остаток hammer обновлён: 45 → 30 (upsert, без ошибки ключа)" [ "$(sql 'SELECT productAmount FROM products WHERE productId = 1')" = 30 ]
  check "добавлен brick, в products 6 строк" [ "$(sql 'SELECT count(*) FROM products')" = 6 ]
}

scenario4() {
  echo; echo "== 4. Отчёт с ошибками: 4 верные строки и 5 ошибочных (лимит пропусков 10)"
  run_app s4.log app --inputFile=file:/data/report-with-errors.csv; local rc=$?
  check "код выхода 0, загрузка COMPLETED" [ $rc -eq 0 ]
  check "загружены 4 верные строки" [ "$(sql 'SELECT count(*) FROM products WHERE productId BETWEEN 11 AND 19')" = 4 ]
  check "5 строк в products_rejected" [ "$(sql "SELECT count(*) FROM products_rejected WHERE inputFile LIKE '%report-with-errors.csv'")" = 5 ]
  show "SELECT lineNumber AS line, rawLine, reason FROM products_rejected WHERE inputFile LIKE '%report-with-errors.csv' ORDER BY id"
  steps_of file:/data/report-with-errors.csv
}

scenario5() {
  echo; echo "== 5. Сбой и продолжение: 10 000 строк, в строках 7001–7012 остаток не число (12 ошибок > лимита 10)"
  local f=file:/data/generated/warehouse-10000.csv
  run_app s5a.log app --inputFile=$f; local rc=$?
  check "первый запуск остановлен: код выхода 1" [ $rc -eq 1 ]
  check "до сбоя зафиксированы 14 чанков по 500: 7000 строк" \
    [ "$(sql 'SELECT count(*) FROM products WHERE productId BETWEEN 100001 AND 110000')" = 7000 ]
  echo "  Склад исправил файл (тот же путь) — запуск с тем же параметром inputFile:"
  ./scripts/generate-data.sh fix-10000 | sed 's/^/  /'
  run_app s5b.log app --inputFile=$f; rc=$?
  check "второй запуск COMPLETED, код выхода 0" [ $rc -eq 0 ]
  check "второй запуск продолжил с 7001-й строки: прочитано 3000" \
    [ "$(sql "SELECT s.read_count FROM batch_step_execution s JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value = '$f' ORDER BY s.step_execution_id DESC LIMIT 1")" = 3000 ]
  check "в products все 10 000 строк файла" \
    [ "$(sql 'SELECT count(*) FROM products WHERE productId BETWEEN 100001 AND 110000')" = 10000 ]
  steps_of $f
}

scenario6() {
  echo; echo "== 6. Временная ошибка БД: другая транзакция держит строку hammer, загрузка ждёт и повторяет чанк"
  docker compose exec -T postgresdb psql -U postgres -d productsdb \
    -c "BEGIN; UPDATE products SET productAmount = productAmount WHERE productId = 1; SELECT pg_sleep(60); COMMIT;" \
    > logs/s6-lock.log 2>&1 &
  local lock_pid=$!
  sleep 2
  run_app s6.log app --inputFile=file:/data/report-2026-12-05.csv &
  local app_pid=$!
  # Ждём, когда вставка загрузки встанет в очередь за блокировкой, и даём первой попытке упасть по lock_timeout (2 с).
  for _ in $(seq 120); do
    [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%INSERT INTO products%'")" != 0 ] && break
    sleep 0.25
  done
  sleep 2.5
  local cancelled
  cancelled=$(sql "SELECT count(*) FROM (SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(60)%' AND pid <> pg_backend_pid()) c")
  echo "  Первая попытка упала по lock_timeout, конкурирующая транзакция завершена (отменено сеансов: $cancelled). Лог приложения:"
  wait $lock_pid
  wait $app_pid; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  check "в логе временная ошибка и повтор" grep -q 'Временная ошибка БД, попытка 1' logs/s6.log
  check "после повтора остаток hammer = 28" [ "$(sql 'SELECT productAmount FROM products WHERE productId = 1')" = 28 ]
  steps_of file:/data/report-2026-12-05.csv
}

scenario7() {
  echo; echo "== 7. Производительность: файл 2 000 строк, 20 таких файлов параллельно, файл за сутки 400 000 строк"
  local t0 t1
  t0=$(date +%s%N)
  run_app s7-2000.log app --inputFile=file:/data/generated/perf-2000.csv > /dev/null; local rc=$?
  t1=$(date +%s%N)
  check "2 000 строк загружены" [ $rc -eq 0 ]
  echo "  2 000 строк: задание $(grep -oE '[0-9]+ мс' logs/s7-2000.log | tail -1), контейнер со стартом JVM $(( (t1 - t0) / 1000000 )) мс"

  t0=$(date +%s%N)
  for i in $(seq -w 1 20); do
    docker compose run --rm -T -e SPRING_MAIN_BANNER_MODE=off app \
      --inputFile=file:/data/generated/parallel-2000-$i.csv > logs/s7-parallel-$i.log 2>&1 &
  done
  wait
  t1=$(date +%s%N)
  echo "  20 загрузок по 2 000 строк одновременно, 20 контейнеров: всё вместе $(( (t1 - t0) / 1000000 )) мс"
  show "SELECT count(*) FILTER (WHERE e.status = 'COMPLETED') AS completed,
               round(min(extract(epoch FROM e.end_time - e.start_time)) * 1000) AS min_ms,
               round(avg(extract(epoch FROM e.end_time - e.start_time)) * 1000) AS avg_ms,
               round(max(extract(epoch FROM e.end_time - e.start_time)) * 1000) AS max_ms
        FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id)
        WHERE p.parameter_value LIKE 'file:/data/generated/parallel-2000-%'"
  check "все 20 загрузок COMPLETED" [ "$(sql "SELECT count(*) FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id) WHERE e.status = 'COMPLETED' AND p.parameter_value LIKE 'file:/data/generated/parallel-2000-%'")" = 20 ]
  check "каждая загрузка 2 000 строк быстрее 30 с" [ "$(sql "SELECT count(*) FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value LIKE 'file:/data/generated/parallel-2000-%' AND e.end_time - e.start_time < interval '30 seconds'")" = 20 ]

  local name=msa5-task4-perf400k peak=0 mem
  docker rm -f $name > /dev/null 2>&1
  docker compose run -d --name $name -e SPRING_MAIN_BANNER_MODE=off app \
    --inputFile=file:/data/generated/perf-400000.csv > /dev/null 2>&1
  while [ "$(docker inspect -f '{{.State.Running}}' $name 2>/dev/null)" = true ]; do
    mem=$(docker stats --no-stream --format '{{.MemUsage}}' $name 2>/dev/null \
      | awk '{ v = $1; u = v; gsub(/[0-9.]/, "", u); gsub(/[A-Za-z]/, "", v);
               if (u == "GiB") v *= 1024; else if (u == "KiB") v /= 1024; printf "%d", v }')
    [ -n "$mem" ] && [ "$mem" -gt "$peak" ] && peak=$mem
    sleep 1
  done
  docker logs $name > logs/s7-400000.log 2>&1
  rc=$(docker inspect -f '{{.State.ExitCode}}' $name); docker rm $name > /dev/null
  app_lines s7-400000.log | grep -E 'Загрузка|JOB FINISHED|executed in'
  check "400 000 строк загружены, код выхода 0" [ "$rc" -eq 0 ]
  echo "  Пик памяти контейнера (docker stats раз в секунду): ${peak} МиБ при лимите 512 МиБ"
  steps_of file:/data/generated/perf-400000.csv
}

echo "Прогон $(date '+%Y-%m-%d %H:%M:%S %z')"
if [[ $# -gt 0 ]]; then
  "scenario$1"
else
  docker compose down -v > /dev/null 2>&1
  docker compose up -d --wait postgresdb 2>&1 | tail -1
  echo "Генерация файлов:"; ./scripts/generate-data.sh
  for n in 1 2 3 4 5 6 7; do "scenario$n"; done
fi
echo
if [ $FAILS -eq 0 ]; then echo "ИТОГ: все проверки OK"; else echo "ИТОГ: проверок с ошибкой — $FAILS"; fi
exit $FAILS
