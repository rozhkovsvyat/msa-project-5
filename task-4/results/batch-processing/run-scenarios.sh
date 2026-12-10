#!/usr/bin/env bash
# Сценарии POC задания 4. Перед запуском: docker compose build.
#   ./run-scenarios.sh        — чистая база (docker compose down -v) и все сценарии по порядку
#   ./run-scenarios.sh 6      — один сценарий на текущей базе
# Нужны bash (возможностей bash 4 скрипт не использует), awk и Docker Compose. Проверено на Docker Compose v5.5.1
# и Git Bash 5 в Windows 11. Логи приложения — в logs/, вывод — в run-scenarios.log:
#   ./run-scenarios.sh 2>&1 | tee run-scenarios.log
# Файл отчёта лежит по пути <склад>/<ГГГГ-ММ-ДД>_<смена>.csv. Загрузка идёт в два шага: loadStep пишет строки
# в products_staging, applyStep переносит весь файл в products одной транзакцией.
set -uo pipefail
export MSYS_NO_PATHCONV=1 # Git Bash на Windows не должен переписывать пути вида /data/...
cd "$(dirname "$0")"
mkdir -p logs
eval "$(grep -E '^[A-Z_]+=' .env | tr -d '\r')"
FAILS=0
T0=$(date +%s)
# Имя compose-проекта: COMPOSE_PROJECT_NAME переопределяет имя из compose-файла (msa5-task4),
# например чтобы поднять второй стенд рядом. Имена контейнеров и сеть скрипт берёт из того же имени.
PROJ=${COMPOSE_PROJECT_NAME:-msa5-task4}
NET=${PROJ}_default # сеть compose-проекта: в ней контейнер-клиент шлёт push-запросы сервису
# Сколько всего секунд за прогон можно ждать, пока другие контейнеры на хосте освободят CPU.
QUIET_LEFT=${QUIET_BUDGET:-600}
# Столбцы остатков для вывода, без служебного updatedAt.
PCOLS="warehouse, productId, productSku, productName, productAmount, productData, reportDate, shift"

ok() { echo "  OK   $*"; }
fail() { echo "  FAIL $*"; FAILS=$((FAILS + 1)); }
check() { local desc=$1; shift; if "$@"; then ok "$desc"; else fail "$desc"; fi; }

# Прерванный прогон не должен оставлять контейнеры на паузе: сценарий 10 ставит процесс A на docker pause
# и снимает её только в конце сценария.
unpause_leftovers() {
  local c
  for c in $(docker ps --filter status=paused --format '{{.Names}}' 2>/dev/null); do
    docker unpause "$c" > /dev/null 2>&1 && echo "Прогон прерван: контейнер $c снят с паузы"
  done
}
trap unpause_leftovers EXIT

sql() { docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" -At -F '|' -c "$1"; }
show() { docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" -c "$1" | sed 's/^/    /'; }

# Строки приложения из лога, сокращённо: время, уровень, класс, сообщение.
app_lines() {
  grep -E '^[0-9-]+T[0-9:.]+Z +(INFO|WARN|ERROR|DEBUG) ' "logs/$1" \
    | grep -E ' (c\.e(xample)?\.b(atchprocessing)?\.|o\.s\.batch\.core\.step\.(AbstractStep|tasklet\.TaskletStep))' \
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
    | awk -v pre="^$PROJ-" '$1 !~ pre { gsub(/%/, "", $2); s += $2 } END { printf "%d", s }'
}

# quiet_host — перед замером времени ждать, пока другие контейнеры займут меньше двух ядер.
# Ожидание за весь прогон ограничено QUIET_LEFT секундами, дальше замер идёт при любой нагрузке.
quiet_host() {
  local load waited=0
  load=$(other_cpu)
  while [ "$load" -ge 200 ] && [ "$QUIET_LEFT" -gt 0 ]; do
    sleep 10; QUIET_LEFT=$((QUIET_LEFT - 10)); waited=$((waited + 10))
    load=$(other_cpu)
  done
  echo "  Другие контейнеры Docker на хосте перед замером: $load % одного ядра (ожидание $waited с)"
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

# rows <первый id> <последний id> [склад] — строк файла в остатках.
rows() { sql "SELECT count(*) FROM products WHERE productId BETWEEN $1 AND $2${3:+ AND warehouse = '$3'}"; }

# staged <первый id> <последний id> — строк файла в промежуточной таблице: загружены, но ещё не применены.
staged() { sql "SELECT count(*) FROM products_staging WHERE productId BETWEEN $1 AND $2"; }

# wait_staged <первый id> <последний id> <сколько> — ждать, пока шаг загрузки зафиксирует столько строк.
wait_staged() {
  for _ in $(seq 600); do
    [ "$(staged "$1" "$2")" -ge "$3" ] && return 0
    sleep 0.2
  done
  return 1
}

# amount_sum <склад> — сумма остатков склада; file_sum <файл в data/> — сумма остатков в файле.
amount_sum() { sql "SELECT coalesce(sum(productAmount), 0) FROM products WHERE warehouse = '$1'"; }
file_sum() { awk -F, '{ s += $4 } END { printf "%d", s }' "data/$1"; }

# Запуски файла по шагам: экземпляр, версия, статус задания, шаг, его статус и счётчики.
steps_of() {
  show "SELECT e.job_execution_id AS run, e.job_instance_id AS instance, left(v.parameter_value, 14) AS version,
               e.status, s.step_name AS step, s.status AS step_status, s.read_count AS read, s.write_count AS written,
               s.read_skip_count + s.process_skip_count AS skipped, s.commit_count AS commits,
               s.rollback_count AS rollbacks, round(extract(epoch FROM s.end_time - s.start_time) * 1000) AS step_ms
        FROM batch_job_execution e
        JOIN batch_step_execution s USING (job_execution_id)
        JOIN batch_job_execution_params p USING (job_execution_id)
        JOIN batch_job_execution_params v ON v.job_execution_id = e.job_execution_id AND v.parameter_name = 'fileVersion'
        WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1'
        ORDER BY s.step_execution_id"
}

# step_count <файл> <шаг> — сколько раз выполнялся шаг по всем запускам файла.
step_count() {
  sql "SELECT count(*) FROM batch_step_execution s JOIN batch_job_execution_params p USING (job_execution_id)
       WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1' AND s.step_name = '$2'"
}

# last_read <файл> — сколько строк прочитал последний запуск шага загрузки.
last_read() {
  sql "SELECT s.read_count FROM batch_step_execution s JOIN batch_job_execution_params p USING (job_execution_id)
       WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1' AND s.step_name = 'loadStep'
       ORDER BY s.step_execution_id DESC LIMIT 1"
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
  echo; echo "== 1. docker compose up: wh-01/2026-11-30_1.csv (данные шаблона) → признак лояльности из loyality_data → products"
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
  show "SELECT $PCOLS FROM products ORDER BY warehouse, productId"
  check "в products 5 строк" [ "$(sql 'SELECT count(*) FROM products')" = 5 ]
  check "склад wh-01, дата 2026-11-30 и смена 1 взяты из пути файла" \
    [ "$(sql "SELECT count(*) FROM products WHERE warehouse = 'wh-01' AND reportDate = '2026-11-30' AND shift = 1")" = 5 ]
  check "SKU 20001, 30001, 50001: Loyality_off из файла заменён на Loyality_on из справочника" \
    [ "$(sql "SELECT count(*) FROM products WHERE productSku IN (20001, 30001, 50001) AND productData = 'Loyality_on'")" = 3 ]
  check "промежуточная таблица после применения пуста" [ "$(sql 'SELECT count(*) FROM products_staging')" = 0 ]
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
  echo; echo "== 3. Отчёт склада wh-01 за следующий день: те же товары с новыми остатками и новый товар"
  run_app s3.log app --inputFile=file:/data/wh-01/2026-12-01_1.csv; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  show "SELECT $PCOLS FROM products ORDER BY warehouse, productId"
  check "остаток hammer обновлён: 45 → 30, отчёт 2026-12-01 новее отчёта 2026-11-30" \
    [ "$(sql "SELECT productAmount || '|' || reportDate FROM products WHERE warehouse = 'wh-01' AND productId = 1")" = "30|2026-12-01" ]
  check "добавлен brick, в products 6 строк" [ "$(sql 'SELECT count(*) FROM products')" = 6 ]
}

scenario4() {
  echo; echo "== 4. Отчёт склада wh-02 с ошибками: 4 верные строки и 5 ошибочных при лимите 10"
  local f=file:/data/wh-02/2026-12-04_1.csv
  run_app s4.log app --inputFile=$f; local rc=$?
  check "код выхода 0, загрузка COMPLETED" [ $rc -eq 0 ]
  check "загружены 4 верные строки" [ "$(rows 11 19 wh-02)" = 4 ]
  show "SELECT lineNumber AS line, rawLine, reason, jobExecutionId AS run FROM products_rejected WHERE inputFile = '$f' ORDER BY lineNumber"
  check "5 отклонённых строк с номером и исходным текстом" \
    [ "$(sql "SELECT count(*) FROM products_rejected WHERE inputFile = '$f' AND lineNumber IS NOT NULL AND rawLine NOT LIKE 'Product[%'")" = 5 ]
  steps_of $f
  check "ошибки проверки не откатывают чанк: откатов 0" \
    [ "$(sql "SELECT s.rollback_count FROM batch_step_execution s JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value = '$f' AND s.step_name = 'loadStep'")" = 0 ]
}

scenario5() {
  echo; echo "== 5. Ошибок больше лимита: склад wh-limit, смена 2 — 10 000 строк, в строках 7001–7012 остаток не число."
  echo "   Остатки по смене 1 не меняются. Затем исправленный файл смены 2 по тому же пути"
  local f1=file:/data/generated/wh-limit/2026-12-04_1.csv f=file:/data/generated/wh-limit/2026-12-04_2.csv
  run_app s5a.log app --inputFile=$f1 > /dev/null; local rc=$?; app_lines s5a.log | grep -E 'Итог'
  check "смена 1 загружена, код выхода 0: 10 000 строк склада wh-limit" [ $rc -eq 0 -a "$(rows 100001 110000 wh-limit)" = 10000 ]
  local sum1; sum1=$(amount_sum wh-limit)
  echo "  Сумма остатков склада wh-limit по смене 1: $sum1. Отчёт смены 2 с ошибками:"
  run_app s5b.log app --inputFile=$f; rc=$?
  check "загрузка остановлена, код выхода 1: ошибка данных" [ $rc -eq 1 ]
  check "остатки не изменились: 10 000 строк смены 1, сумма $sum1" \
    [ "$(sql "SELECT count(*) || '|' || sum(productAmount) FROM products WHERE warehouse = 'wh-limit' AND shift = 1")" = "10000|$sum1" ]
  check "до остановки в промежуточную таблицу зафиксированы 14 чанков по 500: 7 000 строк" [ "$(staged 100001 110000)" = 7000 ]
  check "шаг применения не запускался" [ "$(step_count $f applyStep)" = 0 ]
  show "SELECT lineNumber AS line, rawLine, reason, jobExecutionId AS run FROM products_rejected WHERE inputFile = '$f' ORDER BY lineNumber"
  check "в products_rejected строки 7001–7011, хотя чанк с ними откатился" \
    [ "$(sql "SELECT count(*) FROM products_rejected WHERE inputFile = '$f' AND lineNumber BETWEEN 7001 AND 7011")" = 11 ]
  echo "  Склад исправил файл и загрузил его под тем же именем:"
  ./scripts/generate-data.sh fix-10000 | sed 's/^/  /'
  run_app s5c.log app --inputFile=$f; rc=$?
  check "исправленный файл загружен, код выхода 0" [ $rc -eq 0 ]
  check "это новая версия файла и новый экземпляр задания" \
    [ "$(sql "SELECT count(DISTINCT e.job_instance_id) FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value = '$f'")" = 2 ]
  check "новая версия прочитана с первой строки: прочитано 10 000" [ "$(last_read $f)" = 10000 ]
  check "та же дата и смена: остатки обновлены всеми 10 000 строками смены 2, сумма как в файле" \
    [ "$(sql "SELECT count(*) || '|' || sum(productAmount) FROM products WHERE warehouse = 'wh-limit' AND shift = 2")" = "10000|$(file_sum generated/wh-limit/2026-12-04_2.csv)" ]
  steps_of $f
  echo "  Строки остановленной версии остались в промежуточной таблице: $(staged 100001 110000)"
}

scenario6() {
  echo; echo "== 6. Временная ошибка БД: другая транзакция держит строку hammer склада wh-01, применение отчёта ждёт и повторяется"
  docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" \
    -c "BEGIN; UPDATE products SET productAmount = productAmount WHERE warehouse = 'wh-01' AND productId = 1; SELECT pg_sleep(60); COMMIT;" \
    > logs/s6-lock.log 2>&1 &
  local lock_pid=$!
  sleep 2
  run_app s6.log app --inputFile=file:/data/wh-01/2026-12-02_1.csv &
  local app_pid=$!
  # Ждём, пока применение встанет за блокировкой, и даём первой попытке упасть по lock_timeout (2 с).
  for _ in $(seq 240); do
    [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%INSERT INTO products (%'")" != 0 ] && break
    sleep 0.25
  done
  sleep 2.5
  local cancelled
  cancelled=$(sql "SELECT count(*) FROM (SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(60)%' AND pid <> pg_backend_pid()) c")
  echo "  Первая попытка упала по lock_timeout, транзакция с блокировкой отменена (сеансов: $cancelled). Лог загрузки:"
  wait $lock_pid
  wait $app_pid; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  check "в логе временная ошибка при применении, затем откат, пауза и применение" \
    awk '/Временная ошибка БД при применении отчёта, попытка 1/ { e = NR } /Отчёт применён к остаткам/ { if (e && NR > e) p = 1 } END { exit !p }' logs/s6.log
  check "после повтора остаток hammer = 28" [ "$(sql "SELECT productAmount FROM products WHERE warehouse = 'wh-01' AND productId = 1")" = 28 ]
  steps_of file:/data/wh-01/2026-12-02_1.csv
}

scenario7() {
  echo; echo "== 7. Жёсткое прерывание: docker kill посреди файла на 100 000 строк, затем повторные запуски"
  local f=file:/data/generated/wh-kill/2026-12-04_1.csv name=${PROJ}-kill
  start_bg $name $f
  wait_staged 2000001 2100000 30000
  docker kill $name > /dev/null; docker logs $name > logs/s7a.log 2>&1; docker rm $name > /dev/null
  local done_rows; done_rows=$(staged 2000001 2100000)
  echo "  docker kill (SIGKILL) после $done_rows строк, зафиксированных в промежуточной таблице. Запуск остался в JobRepository:"
  steps_of $f
  check "остатки не тронуты: в products 0 строк файла" [ "$(rows 2000001 2100000)" = 0 ]
  echo "  Сразу повторный запуск:"
  run_app s7b.log app --inputFile=$f; local rc=$?
  check "код выхода 2: запуск ещё считается живым, загрузку не трогаем" [ $rc -eq 2 ]
  echo "  Ждём порог прерванного запуска: 60 с без фиксаций"
  wait_stale $f
  run_app s7c.log app --inputFile=$f; rc=$?
  check "код выхода 0: прерванный запуск помечен FAILED, загрузка продолжена" [ $rc -eq 0 ]
  check "продолжение с последнего коммита: прочитано 100 000 − $done_rows" [ "$(last_read $f)" = $((100000 - done_rows)) ]
  check "в products все 100 000 строк файла, промежуточная таблица пуста" \
    [ "$(rows 2000001 2100000)" = 100000 -a "$(staged 2000001 2100000)" = 0 ]
  steps_of $f
}

scenario8() {
  echo; echo "== 8. Остановка контейнера: docker stop (SIGTERM) посреди файла на 100 000 строк"
  local f=file:/data/generated/wh-stop/2026-12-04_1.csv name=${PROJ}-stop
  start_bg $name $f
  wait_staged 2100001 2200000 30000
  docker stop -t 20 $name > /dev/null
  docker logs $name > logs/s8a.log 2>&1
  local rc; rc=$(docker inspect -f '{{.State.ExitCode}}' $name); docker rm $name > /dev/null
  app_lines s8a.log | grep -E 'Остановка|остановлены|Загрузка|Итог'
  local done_rows; done_rows=$(staged 2100001 2200000)
  check "загрузка остановилась на границе чанка со статусом STOPPED" [ "$(status_of $f 1)" = STOPPED ]
  check "остатки не тронуты: в products 0 строк файла" [ "$(rows 2100001 2200000)" = 0 ]
  echo "  Код выхода контейнера $rc (SIGTERM), в промежуточной таблице $done_rows строк. Повторный запуск:"
  run_app s8b.log app --inputFile=$f; rc=$?
  check "код выхода 0, без ожидания порога" [ $rc -eq 0 ]
  check "продолжение с последнего коммита: прочитано 100 000 − $done_rows" [ "$(last_read $f)" = $((100000 - done_rows)) ]
  check "в products все 100 000 строк файла" [ "$(rows 2100001 2200000)" = 100000 ]
  steps_of $f
}

scenario9() {
  echo; echo "== 9. Обрыв соединения с БД: pg_terminate_backend для всех соединений загрузки посреди файла"
  local f=file:/data/generated/wh-conn/2026-12-04_1.csv name=${PROJ}-conn
  start_bg $name $f
  wait_staged 2200001 2300000 30000
  local killed
  killed=$(sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = 'batch-processing'")
  finish_bg $name s9a.log
  app_lines s9a.log | grep -E 'ERROR|Загрузка|Итог'
  local done_rows; done_rows=$(staged 2200001 2300000)
  check "соединения закрыты ($killed), загрузка остановлена, код выхода 3: сбой инфраструктуры" [ "$RC" = 3 ]
  check "остатки не тронуты: в products 0 строк файла" [ "$(rows 2200001 2300000)" = 0 ]
  steps_of $f
  echo "  В промежуточной таблице $done_rows строк. Повторный запуск:"
  run_app s9b.log app --inputFile=$f; local rc=$?
  check "код выхода 0" [ $rc -eq 0 ]
  # Обрыв соединения может попасть между фиксацией чанка и flush контекста шага:
  # позиция продолжения тогда сдвинута на один чанк, поэтому допуск ±500 строк.
  local read_rows; read_rows=$(last_read $f); local expect=$((100000 - done_rows)); local drift=$((read_rows - expect))
  check "продолжение с последнего коммита: прочитано 100 000 − $done_rows с допуском ±500 (чанк между коммитом и flush контекста)" \
    [ $drift -ge -500 -a $drift -le 500 ]
  check "в products все 100 000 строк файла" [ "$(rows 2200001 2300000)" = 100000 ]
  steps_of $f
}

# pause_without_writes <контейнер> — docker pause в момент, когда у загрузки нет незафиксированной записи:
# транзакция чанка открыта, но строки ещё не записаны и блокировок строк нет. Иначе снять паузу и попробовать снова.
pause_without_writes() {
  local ip; ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1")
  for _ in $(seq 100); do
    docker pause "$1" > /dev/null
    [ "$(sql "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid)
              WHERE a.client_addr = '$ip' AND l.locktype = 'transactionid'")" = 0 ] && return 0
    docker unpause "$1" > /dev/null
    sleep 0.2
  done
  return 1
}

# wait_stale <файл> — ждать, пока у запусков файла не будет фиксаций дольше порога 60 с.
wait_stale() {
  for _ in $(seq 120); do
    [ "$(sql "SELECT extract(epoch FROM localtimestamp - max(s.last_updated))::int > 61 FROM batch_step_execution s
              JOIN batch_job_execution_params p USING (job_execution_id) WHERE p.parameter_value = '$1'")" = t ] && return
    sleep 1
  done
}

# status_of <файл> <номер запуска по порядку, с 1> — статус запуска файла.
status_of() {
  sql "SELECT e.status FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id)
       WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1' ORDER BY e.job_execution_id LIMIT 1 OFFSET $(($2 - 1))"
}

# end_of <файл> <номер запуска по порядку, с 1> — время окончания запуска.
end_of() {
  sql "SELECT e.end_time FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id)
       WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1' ORDER BY e.job_execution_id LIMIT 1 OFFSET $(($2 - 1))"
}

# read_of <файл> <номер запуска по порядку, с 1> — сколько строк прочитал шаг загрузки этого запуска.
read_of() {
  sql "SELECT s.read_count FROM batch_step_execution s JOIN batch_job_execution_params p USING (job_execution_id)
       WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1' AND s.step_name = 'loadStep'
       ORDER BY s.step_execution_id LIMIT 1 OFFSET $(($2 - 1))"
}

scenario10() {
  echo; echo "== 10. Зависший живой процесс: docker pause дольше 60 с, загрузку перехватывает другой процесс, затем первый оживает"
  local f=file:/data/generated/wh-pause/2026-12-04_1.csv a=${PROJ}-pause-a b=${PROJ}-pause-b first=2300001 last=2400000
  start_bg $a $f
  wait_staged $first $last 20000
  check "процесс A поставлен на паузу без незафиксированной записи" pause_without_writes $a
  local a_rows; a_rows=$(staged $first $last)
  echo "  docker pause процесса A после $a_rows строк в промежуточной таблице: процесс жив, транзакция чанка открыта."
  echo "  Ждём порог прерванного запуска: 60 с без фиксаций"
  wait_stale $f
  echo "  Процесс B, например повторная доставка, перехватывает загрузку. Через 10 000 строк его останавливает docker stop:"
  start_bg $b $f
  wait_staged $first $last $((a_rows + 10000))
  docker stop -t 20 $b > /dev/null
  finish_bg $b s10b.log
  app_lines s10b.log | grep -E 'прерван|Загрузка|Итог'
  local b_rows; b_rows=$(staged $first $last)
  local ok=no; [ "$(status_of $f 2)" = STOPPED ] && [ "$(read_of $f 2)" = $((b_rows - a_rows)) ] && ok=yes
  check "B пометил запуск A как FAILED, продолжил с его последнего коммита и остановлен: STOPPED" [ $ok = yes ]
  echo "  docker unpause: процесс A оживает и пытается зафиксировать свой чанк"
  docker unpause $a > /dev/null
  finish_bg $a s10a.log
  app_lines s10a.log | grep -E 'Загрузка|Итог'
  check "в логе A: коммит не прошёл, версия шага уже изменилась (OptimisticLockingFailureException)" \
    grep -q 'OptimisticLockingFailureException' logs/s10a.log
  ok=no; [ "$RC" = 3 ] && [ "$(status_of $f 1)" = UNKNOWN ] && ok=yes
  check "A: код выхода 3, его запуск снова в статусе UNKNOWN, хотя B пометил его FAILED" [ $ok = yes ]
  check "строки чанка A откатились: в промежуточной таблице по-прежнему $b_rows, в products 0" \
    [ "$(staged $first $last)" = "$b_rows" -a "$(rows $first $last)" = 0 ]
  local a_end; a_end=$(end_of $f 1)
  echo "  Последний запуск — B в статусе STOPPED, более ранний — A в статусе UNKNOWN:"
  steps_of $f
  echo "  Повторная доставка, процесс C:"
  run_app s10c.log app --inputFile=$f; local rc=$?
  ok=no; [ $rc -eq 0 ] && grep -q 'UNKNOWN. Помечаю FAILED' logs/s10c.log && ok=yes
  check "код выхода 0: UNKNOWN у раннего запуска A переведён в FAILED без ручного UPDATE, загрузка продолжена" [ $ok = yes ]
  local b_read c_read; b_read=$(read_of $f 2); c_read=$(last_read $f)
  check "сверка строк: A $a_rows + B $b_read + C $c_read = 100 000" [ $((a_rows + b_read + c_read)) = 100000 ]
  check "в products все 100 000 строк файла" [ "$(rows $first $last)" = 100000 ]
  check "время окончания, которое A записал сам, при переводе в FAILED не изменилось: $a_end" [ "$(end_of $f 1)" = "$a_end" ]
  steps_of $f
}

# push_body <objectId> — тело push-запроса Pub/Sub с уведомлением GCS.
push_body() {
  echo "{\"message\":{\"attributes\":{\"bucketId\":\"reports\",\"objectId\":\"$1\",\"eventType\":\"OBJECT_FINALIZE\"},\"messageId\":\"$1\"},\"subscription\":\"report-uploaded-push\"}"
}

# push <файл>... — push-запросы в сервис из отдельного контейнера-клиента, все одновременно; печатает «HTTP-код файл».
push() {
  local body=""
  for obj in "$@"; do
    body+="curl -s -o /dev/null -w '%{http_code} $obj\n' -X POST -H 'Content-Type: application/json' "
    body+="-d '$(push_body "$obj")' http://loader:8080/pubsub/push & "
  done
  docker run --rm --network $NET --entrypoint bash batch-processing -c "$body wait" | sort
}

# push_one <файл> — один push-запрос; печатает «HTTP-код итог: файл — описание».
push_one() {
  docker run --rm --network $NET --entrypoint curl batch-processing -s -w ' %{http_code}' -X POST \
    -H 'Content-Type: application/json' -d "$(push_body "$1")" http://loader:8080/pubsub/push \
    | awk '{ code = $NF; $NF = ""; sub(/ $/, ""); print code, $0 }'
}

scenario11() {
  echo; echo "== 11. Режим service (как Cloud Run): push-запросы Pub/Sub, 1 vCPU, 512 МиБ, до 20 загрузок одновременно"
  docker compose --profile service up -d --wait loader > /dev/null 2>&1
  echo "  \$ docker compose --profile service ps -a"
  docker compose --profile service ps -a --format 'table {{.Name}}\t{{.Image}}\t{{.Status}}' | sed 's/^/    /'
  docker compose --profile service logs --no-log-prefix loader 2>/dev/null | grep -o 'Режим service.*' | sed 's/^/    /'

  quiet_host
  echo "  20 складов по 2 000 строк — 20 push-запросов одновременно:"
  local files=() i; for i in $(seq -w 1 20); do files+=("generated/wh-par-$i/2026-12-04_1.csv"); done
  rm -f logs/s11-samples.txt; touch logs/s11-sampling
  ( while [ -f logs/s11-sampling ]; do
      echo "$(mem_mib ${PROJ}-loader-1) $(sql "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'batch-processing'")" >> logs/s11-samples.txt
      sleep 0.5
    done ) &
  local sampler=$!
  push "${files[@]}" > logs/s11-codes.txt
  rm -f logs/s11-sampling; wait $sampler
  sed 's/^/    /' logs/s11-codes.txt
  check "все 20 ответов HTTP 200" [ "$(grep -c '^200 ' logs/s11-codes.txt)" = 20 ]
  echo "  Начало и конец каждой загрузки, мс от первого старта:"
  local runs="SELECT e.job_execution_id AS run, substring(p.parameter_value from 'wh-par-[0-9]+') AS warehouse, e.status,
                     e.start_time, e.end_time FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id)
              WHERE p.parameter_name = 'inputFile' AND p.parameter_value LIKE 'file:/data/generated/wh-par-%'"
  show "WITH r AS ($runs), t0 AS (SELECT min(start_time) AS t FROM r)
        SELECT run, warehouse, status, round(extract(epoch FROM start_time - t) * 1000) AS start_ms,
               round(extract(epoch FROM end_time - t) * 1000) AS end_ms,
               round(extract(epoch FROM end_time - start_time) * 1000) AS ms,
               (SELECT count(*) FROM r r2 WHERE r2.start_time <= r.start_time AND r2.end_time > r.start_time) AS running_at_start
        FROM r, t0 ORDER BY start_time"
  local peak_runs; peak_runs=$(sql "WITH r AS ($runs) SELECT max((SELECT count(*) FROM r r2 WHERE r2.start_time <= r.start_time AND r2.end_time > r.start_time)) FROM r")
  check "все 20 загрузок COMPLETED" [ "$(sql "WITH r AS ($runs) SELECT count(*) FROM r WHERE status = 'COMPLETED'")" = 20 ]
  check "в остатках 20 складов по 2 000 строк" \
    [ "$(sql "SELECT count(DISTINCT warehouse) || '|' || count(*) FROM products WHERE warehouse LIKE 'wh-par-%'")" = "20|40000" ]
  check "в пике одновременно шло $peak_runs загрузок из 20" [ "$peak_runs" -ge 18 ]
  check "каждая загрузка 2 000 строк короче 30 с" [ "$(sql "WITH r AS ($runs) SELECT count(*) FROM r WHERE end_time - start_time < interval '30 seconds'")" = 20 ]
  local conflicts; conflicts=$(docker compose --profile service logs loader 2>/dev/null | grep -c 'пересеклось с параллельным запуском')
  echo "  Конфликтов SERIALIZABLE при создании запусков, повторены: $conflicts"
  echo "  Пик памяти сервиса $(awk '{ if ($1 > m) m = $1 } END { print m }' logs/s11-samples.txt) МиБ при лимите 512 МиБ," \
       "пик соединений загрузки с БД $(awk '{ if ($2 > m) m = $2 } END { print m }' logs/s11-samples.txt)"
  echo "  Другие контейнеры Docker на хосте после замера: $(other_cpu) % одного ядра"

  # Прерванная загрузка идёт в отдельном контейнере cli, чтобы не трогать пул соединений сервиса.
  race "после обрыва соединения (статус UNKNOWN)" wh-race-conn 400001 conn
  race "после SIGTERM (статус STOPPED)" wh-race-stop 420001 stop
  docker compose --profile service logs --no-log-prefix loader > logs/s11-loader.log 2>&1
  echo; echo "  Лог сервиса по перезапускам (полный — logs/s11-loader.log):"
  app_lines s11-loader.log | grep -E 'race-' | grep -E 'Итог|прерван|UNKNOWN|пересеклось|загружает'

  echo; echo "  Сообщение без objectId и файл не по соглашению об имени:"
  local bad; bad=$(docker run --rm --network $NET --entrypoint curl batch-processing -s -o /dev/null -w '%{http_code}' \
    -X POST -H 'Content-Type: application/json' -d '{"message":{"attributes":{},"messageId":"no-object"},"subscription":"report-uploaded-push"}' \
    http://loader:8080/pubsub/push)
  check "ответ $bad: сообщение некорректно, после лимита доставок оно уйдёт в топик недоставленных" [ "$bad" = 400 ]
  local badname; badname=$(push_one report-2026-12-04.csv)
  echo "    $badname"
  check "файл в корне бакета без склада: ответ 400 BAD_NAME, загрузка не начата" \
    [ "${badname%% *}" = 400 -a -z "$(status_of file:/data/report-2026-12-04.csv 1)" ]
  svc_conn
  svc_stop
  docker compose --profile service logs --no-log-prefix loader > logs/s11-loader.log 2>&1
  docker compose --profile service stop loader > /dev/null 2>&1
}

# Ответ 503 в режиме service: обрыв всех соединений сервиса с БД во время push-запроса, затем повторные доставки.
svc_conn() {
  local obj=generated/wh-svc-conn/2026-12-04_1.csv first=440001 last=460000
  local f=file:/data/$obj
  echo; echo "  Обрыв всех соединений сервиса с БД (pg_terminate_backend) во время push-запроса:"
  push_one $obj > logs/s11-svc-conn.txt &
  local pid=$!
  wait_staged $first $last 5000
  local ip killed; ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' ${PROJ}-loader-1)
  killed=$(sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE client_addr = '$ip'")
  wait $pid
  local done_rows; done_rows=$(staged $first $last)
  echo "    закрыто соединений: $killed, в промежуточной таблице строк: $done_rows. Ответ сервиса (HTTP-код и итог):"
  sed 's/^/    /' logs/s11-svc-conn.txt
  local ok=no; grep -q '^503 INFRA_ERROR' logs/s11-svc-conn.txt && [ "$(status_of $f 1)" = UNKNOWN ] && ok=yes
  check "ответ 503 INFRA_ERROR, запуск в статусе UNKNOWN" [ $ok = yes ]
  echo "    повторные доставки, как у Pub/Sub, до ответа 200:"
  local i r=""
  for i in $(seq 2 30); do
    r=$(push_one $obj); echo "    доставка $i: $r" | tee -a logs/s11-svc-conn.txt
    [ "${r%% *}" = 200 ] && break
    sleep 3
  done
  check "доставка ответила 200 и продолжила с последнего коммита: прочитано 20 000 − $done_rows" \
    [ "${r%% *}" = 200 -a "$(last_read $f)" = $((20000 - done_rows)) ]
  check "в products все 20 000 строк файла" [ "$(rows $first $last)" = 20000 ]
  steps_of $f
}

# Ответ 503 в режиме service: docker stop во время push-запроса и ещё один запрос во время остановки.
# Чтобы остановка пришлась на применение отчёта, другая транзакция вставляет и держит строку этого склада:
# применение ждёт её, падает по lock_timeout и между попытками замечает остановку.
svc_stop() {
  local obj=generated/wh-svc-stop/2026-12-04_1.csv first=460001 last=480000
  local f=file:/data/$obj late=generated/wh-svc-late/2026-12-04_1.csv lock_id=$((460001 + 7000))
  echo; echo "  Остановка сервиса (docker stop) во время push-запроса и ещё один запрос во время остановки:"
  docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" \
    -c "BEGIN; INSERT INTO products ($PCOLS) VALUES ('wh-svc-stop', $lock_id, 0, 'lock', 0, 'Loyality_off', '2026-12-04', 1); SELECT pg_sleep(60); COMMIT;" \
    > logs/s11-svc-stop-lock.log 2>&1 &
  local lock_pid=$!
  for _ in $(seq 60); do
    [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep' AND query LIKE '%pg_sleep(60)%'")" != 0 ] && break
    sleep 0.5
  done
  push_one $obj > logs/s11-svc-stop.txt &
  local push_pid=$!
  for _ in $(seq 240); do
    [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%INSERT INTO products (%'
              AND query NOT LIKE '%pg_sleep%'")" != 0 ] && break
    sleep 0.25
  done
  echo "    шаг загрузки записал в промежуточную таблицу $(staged $first $last) строк, применение ждёт строку $lock_id. docker stop сервиса:"
  docker compose --profile service stop -t 20 loader > /dev/null 2>&1 &
  local stop_pid=$!
  # Применение замечает остановку, как только текущая попытка упадёт по lock_timeout, то есть меньше чем за 2 с.
  # Чтобы второй запрос точно попал в это окно, внутри контейнера идёт пробный запрос с путём не по соглашению:
  # пока сервис работает, он получает 400 и загрузку не начинает, с начала остановки — 503. Сразу после 503
  # уходит настоящий запрос.
  local late_reply
  late_reply=$(docker compose --profile service exec -T -e PROBE="$(push_body shutdown-probe.csv)" \
    -e LATE="$(push_body $late)" loader bash -c '
      post() { curl -s -X POST -H "Content-Type: application/json" -d "$1" http://localhost:8080/pubsub/push "${@:2}"; }
      for _ in $(seq 200); do
        [ "$(post "$PROBE" -o /dev/null -w "%{http_code}")" = 503 ] && break
        sleep 0.05
      done
      post "$LATE" -w " %{http_code}"' \
    | awk '{ code = $NF; $NF = ""; sub(/ $/, ""); print code, $0 }')
  echo "    запрос файла $late, как только пробный запрос получил 503: $late_reply"
  # Блокировку держим, пока применение не заметит остановку: иначе очередная попытка пройдёт.
  for _ in $(seq 120); do
    [ "$(status_of $f 1)" = STOPPED ] && break
    sleep 0.25
  done
  sql "SELECT count(pg_cancel_backend(pid)) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(60)%' AND pid <> pg_backend_pid()" > /dev/null
  wait $lock_pid; wait $push_pid; wait $stop_pid
  echo "    транзакция со строкой $lock_id отменена. Ответ на запрос, во время которого остановили сервис:"
  sed 's/^/    /' logs/s11-svc-stop.txt
  docker compose --profile service logs --no-log-prefix loader > logs/s11-loader.log 2>&1
  app_lines s11-loader.log | grep -E 'Остановка приложения|остановлены|не начинаю|при применении|interruption executing step|(Загрузка|Итог).*wh-svc-stop' \
    | grep -v shutdown-probe
  local ok=no
  echo "$late_reply" | grep -q '^503 SHUTTING_DOWN' && [ -z "$(status_of file:/data/$late 1)" ] && ok=yes
  check "запрос во время остановки: ответ 503 SHUTTING_DOWN, загрузка не начата" [ $ok = yes ]
  ok=no; grep -q '^503 STOPPED' logs/s11-svc-stop.txt && [ "$(status_of $f 1)" = STOPPED ] && ok=yes
  check "идущая загрузка остановлена между попытками применения: ответ 503 STOPPED" [ $ok = yes ]
  check "остатки склада не тронуты: в products 0 строк файла, в промежуточной таблице все 20 000" \
    [ "$(rows $first $last)" = 0 -a "$(staged $first $last)" = 20000 ]
  echo "    код выхода контейнера сервиса: $(docker inspect -f '{{.State.ExitCode}}' ${PROJ}-loader-1)"
  docker compose --profile service up -d --wait loader > /dev/null 2>&1
  echo "    сервис запущен снова, повторные доставки обоих сообщений:"
  push $obj $late | sed 's/^/    /' | tee -a logs/s11-svc-stop.txt
  check "оба ответа 200" [ "$(grep -c '^    200 ' logs/s11-svc-stop.txt)" = 2 ]
  check "продолжение повторило только применение: шаг загрузки выполнялся один раз, применение — два" \
    [ "$(step_count $f loadStep)|$(step_count $f applyStep)" = "1|2" ]
  check "в products все 20 000 строк файла и 2 000 строк второго" \
    [ "$(rows $first $last)" = 20000 -a "$(rows 480001 482000)" = 2000 ]
  steps_of $f
}

# race <описание> <склад> <первый id> conn|stop — два одновременных перезапуска одной прерванной загрузки
# (повторная доставка Pub/Sub и ручной запуск).
race() {
  local obj=generated/$2/2026-12-04_1.csv name=${PROJ}-race first=$3 last=$(($3 + 19999)) ip killed
  local f=file:/data/$obj
  echo; echo "  Два одновременных перезапуска одной прерванной загрузки $1:"
  start_bg $name $f
  wait_staged $first $last 5000
  if [ "$4" = conn ]; then
    ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $name)
    killed=$(sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE client_addr = '$ip'")
    echo "    загрузка в контейнере cli, закрыто соединений: $killed"
  else
    docker stop -t 20 $name > /dev/null
    echo "    загрузка в контейнере cli, docker stop"
  fi
  finish_bg $name "s11-$2-first.log"
  echo "    код выхода $RC, в промежуточной таблице $(staged $first $last) строк, статус запуска: $(status_of $f 1)"
  echo "    два push-запроса одного файла одновременно:"
  push $obj $obj | sed 's/^/    /' | tee "logs/s11-$2.txt"
  check "загрузку продолжил один запрос, второй получил 409: ответы 200 и 409" \
    [ "$(awk '{ print $1 }' "logs/s11-$2.txt" | sort | tr '\n' ' ')" = "200 409 " ]
  check "запуски одной версии файла не пересекались по времени" [ "$(overlapping_runs $f)" = 0 ]
  check "в products все 20 000 строк файла" [ "$(rows $first $last)" = 20000 ]
  steps_of $f
}

scenario12() {
  echo; echo "== 12. Производительность и память в режиме cli: файл 2 000 строк и суточный объём 400 000 строк одним файлом"
  quiet_host
  start_bg ${PROJ}-perf2000 file:/data/generated/wh-perf-2000/2026-12-04_1.csv
  finish_bg ${PROJ}-perf2000 s12-2000.log
  check "2 000 строк загружены, код выхода 0" [ "$RC" = 0 ]
  local job_ms; job_ms=$(grep -oE 'Загрузка COMPLETED.* ([0-9]+) мс' logs/s12-2000.log | grep -oE '[0-9]+ мс$')
  echo "  2 000 строк: задание $job_ms, контейнер со стартом JVM $WALL_MS мс, пик памяти $PEAK МиБ"
  app_lines s12-2000.log | grep -E 'Время шагов'
  check "2 000 строк вместе со стартом контейнера быстрее 30 с" [ "$WALL_MS" -lt 30000 ]

  quiet_host
  start_bg ${PROJ}-perf400k file:/data/generated/wh-perf-400k/2026-12-04_1.csv
  finish_bg ${PROJ}-perf400k s12-400000.log
  app_lines s12-400000.log | grep -E 'Загрузка|Время шагов|применён'
  check "400 000 строк загружены, код выхода 0" [ "$RC" = 0 ]
  echo "  400 000 строк: контейнер $WALL_MS мс, пик памяти $PEAK МиБ при лимите 512 МиБ"
  echo "  Другие контейнеры Docker на хосте после замера: $(other_cpu) % одного ядра"
  steps_of file:/data/generated/wh-perf-400k/2026-12-04_1.csv
}

scenario13() {
  echo; echo "== 13. Ошибок ровно столько, сколько разрешает лимит: склад wh-ten, 2 000 строк, ошибки в строках 1001–1010"
  local f=file:/data/generated/wh-ten/2026-12-04_1.csv
  run_app s13.log app --inputFile=$f > /dev/null; local rc=$?; app_lines s13.log | grep -E 'Загрузка|применён|Итог'
  check "код выхода 0, загрузка COMPLETED" [ $rc -eq 0 -a "$(status_of $f 1)" = COMPLETED ]
  check "в products 1 990 верных строк склада wh-ten" [ "$(rows 500001 502000 wh-ten)" = 1990 ]
  check "в products_rejected 10 строк: 1001–1010" \
    [ "$(sql "SELECT count(*) || '|' || min(lineNumber) || '|' || max(lineNumber) FROM products_rejected WHERE inputFile = '$f'")" = "10|1001|1010" ]
  check "ошибочных строк в остатках нет" [ "$(sql "SELECT count(*) FROM products WHERE warehouse = 'wh-ten' AND productId BETWEEN 501001 AND 501010")" = 0 ]
  steps_of $f
}

scenario14() {
  echo; echo "== 14. Старый отчёт после нового: склад wh-01, в остатках отчёт 2026-12-02 смены 1, приходит отчёт 2026-12-01 смены 2"
  show "SELECT $PCOLS FROM products WHERE warehouse = 'wh-01' ORDER BY productId"
  local f=file:/data/wh-01/2026-12-01_2.csv
  echo "  В файле 2026-12-01_2: hammer 33, brick 490 и новый товар cement 50"
  run_app s14a.log app --inputFile=$f > /dev/null; local rc=$?; app_lines s14a.log | grep -E 'применён|Итог'
  check "код выхода 0" [ $rc -eq 0 ]
  check "в логе: применена 1 строка, 2 не применены — в остатках отчёт новее" \
    grep -q 'применено строк 1, не применено — в остатках отчёт новее: 2' logs/s14a.log
  check "hammer 28 и brick 480 из отчёта 2026-12-02 не затёрты" \
    [ "$(sql "SELECT string_agg(productAmount || '@' || reportDate, ' ' ORDER BY productId) FROM products WHERE warehouse = 'wh-01' AND productId IN (1, 6)")" = "28@2026-12-02 480@2026-12-02" ]
  check "cement, которого в остатках не было, добавлен из отчёта 2026-12-01 смены 2" \
    [ "$(sql "SELECT productAmount || '@' || reportDate || '#' || shift FROM products WHERE warehouse = 'wh-01' AND productId = 7")" = "50@2026-12-01#2" ]
  local f2=file:/data/wh-01/2026-12-02_2.csv
  echo "  Отчёт 2026-12-02 смены 2: hammer 25"
  run_app s14b.log app --inputFile=$f2 > /dev/null; rc=$?; app_lines s14b.log | grep -E 'применён|Итог'
  check "код выхода 0, вторая смена того же дня новее первой: hammer = 25, смена 2" \
    [ $rc -eq 0 -a "$(sql "SELECT productAmount || '#' || shift FROM products WHERE warehouse = 'wh-01' AND productId = 1")" = "25#2" ]
  show "SELECT $PCOLS FROM products WHERE warehouse = 'wh-01' ORDER BY productId"
}

scenario15() {
  echo; echo "== 15. Два склада, одни и те же товары 600001–620000 с разными остатками, загрузки одновременно"
  local n=file:/data/generated/wh-north/2026-12-04_1.csv s=file:/data/generated/wh-south/2026-12-04_1.csv
  start_bg ${PROJ}-north $n
  start_bg ${PROJ}-south $s
  finish_bg ${PROJ}-north s15-north.log; local rc_n=$RC
  finish_bg ${PROJ}-south s15-south.log; local rc_s=$RC
  app_lines s15-north.log | grep -E 'применён|Итог'
  app_lines s15-south.log | grep -E 'применён|Итог'
  check "обе загрузки завершились с кодом 0" [ "$rc_n|$rc_s" = "0|0" ]
  check "загрузки шли одновременно: интервалы пересекаются" \
    [ "$(sql "SELECT count(*) FROM batch_job_execution a JOIN batch_job_execution_params pa USING (job_execution_id),
                     batch_job_execution b JOIN batch_job_execution_params pb USING (job_execution_id)
              WHERE pa.parameter_value = '$n' AND pb.parameter_value = '$s'
                AND a.start_time < b.end_time AND b.start_time < a.end_time")" = 1 ]
  check "у каждого товара две строки остатка — по одной на склад: 40 000" [ "$(rows 600001 620000)" = 40000 ]
  check "суммы остатков складов совпадают с файлами: wh-north $(file_sum generated/wh-north/2026-12-04_1.csv), wh-south $(file_sum generated/wh-south/2026-12-04_1.csv)" \
    [ "$(amount_sum wh-north)|$(amount_sum wh-south)" = "$(file_sum generated/wh-north/2026-12-04_1.csv)|$(file_sum generated/wh-south/2026-12-04_1.csv)" ]
  show "SELECT $PCOLS FROM products WHERE productId IN (600001, 600002) ORDER BY productId, warehouse"
}

scenario16() {
  echo; echo "== 16. Повтор применения: отчёт применён, а итог шага в JobRepository не записан. Склад wh-idem, смена 1, затем смена 2"
  local f1=file:/data/generated/wh-idem/2026-12-04_1.csv f=file:/data/generated/wh-idem/2026-12-04_2.csv name=${PROJ}-idem
  run_app s16a.log app --inputFile=$f1 > /dev/null; local rc=$?; app_lines s16a.log | grep -E 'Итог'
  check "смена 1 применена, код выхода 0: 2 000 строк склада wh-idem" [ $rc -eq 0 -a "$(rows 700001 702000 wh-idem)" = 2000 ]
  echo "  Транзакция 1 держит строку 700001 склада wh-idem: применение смены 2 ждёт её и повторяется по lock_timeout"
  docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" \
    -c "BEGIN; SELECT productId FROM products WHERE warehouse = 'wh-idem' AND productId = 700001 FOR UPDATE; SELECT pg_sleep(60); COMMIT;" \
    > logs/s16-lock-row.log 2>&1 &
  local row_pid=$!
  sleep 2
  start_bg $name $f
  for _ in $(seq 240); do
    [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%DELETE FROM products_staging%'")" != 0 ] && break
    sleep 0.25
  done
  local sid; sid=$(sql "SELECT s.step_execution_id FROM batch_step_execution s JOIN batch_job_execution_params p USING (job_execution_id)
                        WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$f' AND s.step_name = 'applyStep'")
  echo "  Транзакция 2 держит строку шага применения $sid в batch_step_execution: итог шага записать не удастся"
  docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" \
    -c "BEGIN; SELECT step_execution_id FROM batch_step_execution WHERE step_execution_id = $sid FOR UPDATE; SELECT pg_sleep(30); COMMIT;" \
    > logs/s16-lock-step.log 2>&1 &
  local step_pid=$!
  for _ in $(seq 60); do
    [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep' AND query LIKE '%pg_sleep(30)%'")" != 0 ] && break
    sleep 0.25
  done
  echo "  Транзакция 1 отменена: применение проходит и фиксируется"
  sql "SELECT count(pg_cancel_backend(pid)) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(60)%' AND pid <> pg_backend_pid()" > /dev/null
  finish_bg $name s16b.log
  sql "SELECT count(pg_cancel_backend(pid)) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(30)%' AND pid <> pg_backend_pid()" > /dev/null
  wait $row_pid; wait $step_pid
  app_lines s16b.log | grep -E 'применении|применён|JobRepository|Загрузка|Итог'
  check "код выхода 3, запуск в статусе UNKNOWN: итог применения в JobRepository не записан" [ "$RC|$(status_of $f 1)" = "3|UNKNOWN" ]
  local applied; applied=$(sql "SELECT count(*) || '|' || sum(productAmount) || '|' || max(updatedAt) FROM products WHERE warehouse = 'wh-idem' AND shift = 2")
  check "при этом транзакция применения зафиксирована: 2 000 строк смены 2, сумма как в файле, промежуточная таблица пуста" \
    [ "${applied%|*}" = "2000|$(file_sum generated/wh-idem/2026-12-04_2.csv)" -a "$(staged 700001 702000)" = 0 ]
  steps_of $f
  echo "  Повторная доставка:"
  run_app s16c.log app --inputFile=$f; rc=$?
  check "код выхода 0: UNKNOWN переведён в FAILED, повторено только применение" \
    [ "$rc|$(step_count $f loadStep)|$(step_count $f applyStep)" = "0|1|2" ]
  check "повтор применения ничего не нашёл: применено строк 0" grep -q 'применено строк 0, не применено — в остатках отчёт новее: 0' logs/s16c.log
  check "остатки не переписаны: число строк, сумма и время последнего обновления те же" \
    [ "$(sql "SELECT count(*) || '|' || sum(productAmount) || '|' || max(updatedAt) FROM products WHERE warehouse = 'wh-idem' AND shift = 2")" = "$applied" ]
  steps_of $f
}

scenario17() {
  echo; echo "== 17. Отчёт с датой позже сегодняшней: склад wh-future, отчёт за завтра, затем тот же отчёт за сегодня"
  local today tomorrow
  today=$(sql "SELECT (now() AT TIME ZONE 'Europe/Moscow')::date")
  tomorrow=$(sql "SELECT (now() AT TIME ZONE 'Europe/Moscow')::date + 1")
  ./scripts/generate-data.sh future "$today" "$tomorrow" | sed 's/^/  /'
  local f=file:/data/generated/wh-future/${tomorrow}_1.csv f0=file:/data/generated/wh-future/${today}_1.csv
  echo "  Сегодня по Москве $today. Режим cli, отчёт за $tomorrow:"
  run_app s17a.log app --inputFile=$f; local rc=$?
  check "код выхода 1" [ $rc -eq 1 ]
  check "итог FUTURE_DATE: дата позже сегодняшней, загрузка не начата" grep -q 'FUTURE_DATE, код выхода 1, HTTP 400' logs/s17a.log
  check "запуска в JobRepository нет, промежуточная таблица и остатки не тронуты" \
    [ -z "$(status_of $f 1)" -a "$(staged 800001 800100)" = 0 -a "$(rows 800001 800100)" = 0 ]
  echo "  Режим service, push-запрос о том же файле:"
  docker compose --profile service up -d --wait loader > /dev/null 2>&1
  local resp; resp=$(push_one generated/wh-future/${tomorrow}_1.csv)
  echo "    $resp"
  check "ответ 400 FUTURE_DATE: повторные доставки не помогут, после лимита сообщение уйдёт в топик недоставленных" \
    [ "${resp%%:*}" = "400 FUTURE_DATE" ]
  docker compose --profile service logs --no-log-prefix loader > logs/s17-loader.log 2>&1
  docker compose --profile service stop loader > /dev/null 2>&1
  echo "  Тот же отчёт за сегодня, $today, режим cli:"
  run_app s17b.log app --inputFile=$f0 > /dev/null; rc=$?; app_lines s17b.log | grep -E 'Файл|применён|Итог'
  check "код выхода 0: отчёт за сегодня загружен, 100 строк склада wh-future с датой $today" \
    [ $rc -eq 0 -a "$(sql "SELECT count(*) FROM products WHERE warehouse = 'wh-future' AND reportDate = '$today'")" = 100 ]
}

# instance_of <файл> — экземпляр задания последнего запуска файла.
instance_of() {
  sql "SELECT e.job_instance_id FROM batch_job_execution e JOIN batch_job_execution_params p USING (job_execution_id)
       WHERE p.parameter_name = 'inputFile' AND p.parameter_value = '$1' ORDER BY e.job_execution_id DESC LIMIT 1"
}

# age_instance <экземпляр> <дней> — сдвинуть время всех запусков и шагов экземпляра в прошлое. Так выглядит загрузка,
# к которой давно не возвращались: очистка смотрит на последнее время создания, старта, окончания и фиксации.
age_instance() {
  local d="interval '$2 days'"
  sql "UPDATE batch_step_execution s SET create_time = s.create_time - $d, start_time = s.start_time - $d,
         end_time = s.end_time - $d, last_updated = s.last_updated - $d
       FROM batch_job_execution e WHERE e.job_execution_id = s.job_execution_id AND e.job_instance_id = $1" > /dev/null
  sql "UPDATE batch_job_execution SET create_time = create_time - $d, start_time = start_time - $d,
         end_time = end_time - $d, last_updated = last_updated - $d WHERE job_instance_id = $1" > /dev/null
}

# cleanup_call — запрос плановой очистки к сервису, как от Cloud Scheduler; печатает «HTTP-код итог».
cleanup_call() {
  docker run --rm --network $NET --entrypoint curl batch-processing -s -w ' %{http_code}' -X POST \
    http://loader:8080/maintenance/staging-cleanup | awk '{ code = $NF; $NF = ""; sub(/ $/, ""); print code, $0 }'
}

scenario18() {
  echo; echo "== 18. Плановая очистка промежуточной таблицы: загрузки без запусков и фиксаций дольше 7 дней удаляются,"
  echo "   тот же файл после очистки загружается с первой строки"
  local f=file:/data/generated/wh-abandoned/2026-12-04_1.csv name=${PROJ}-abandoned
  local fy=file:/data/generated/wh-young/2026-12-04_1.csv
  start_bg $name $f
  wait_staged 900001 920000 5000
  docker kill $name > /dev/null; docker logs $name > logs/s18a.log 2>&1; docker rm $name > /dev/null
  local done_rows inst; done_rows=$(staged 900001 920000); inst=$(instance_of $f)
  echo "  Загрузка склада wh-abandoned, 20 000 строк, прервана docker kill после $done_rows строк. Экземпляр задания $inst"
  echo "  Склад wh-young: 3 000 строк, в строках 2001–2012 остаток не число:"
  run_app s18b.log app --inputFile=$fy > /dev/null; local rc=$?; app_lines s18b.log | grep -E 'Итог'
  local yinst; yinst=$(instance_of $fy)
  check "загрузка wh-young остановлена на лимите ошибок, код выхода 1, в промежуточной таблице 2 000 строк" \
    [ $rc -eq 1 -a "$(staged 930001 933000)" = 2000 ]
  echo "  Загрузку wh-abandoned больше никто не продолжит: её запуски сдвинуты на 8 дней назад."
  echo "  Загрузка wh-young, экземпляр $yinst, — на 6 дней назад, это меньше срока"
  age_instance $inst 8; age_instance $yinst 6
  show "SELECT jobInstanceId AS instance, count(*) AS staged_rows FROM products_staging GROUP BY jobInstanceId ORDER BY 1"
  show "SELECT e.job_instance_id AS instance, e.job_execution_id AS run, e.status, e.exit_code, e.last_updated
        FROM batch_job_execution e WHERE e.job_instance_id IN ($inst, $yinst) ORDER BY run"
  local before; before="$(sql "SELECT count(*) || '|' || sum(productAmount) FROM products")|$(sql "SELECT count(*) FROM products_rejected")"
  docker compose --profile service up -d --wait loader > /dev/null 2>&1
  echo "  \$ curl -X POST http://loader:8080/maintenance/staging-cleanup   # в облаке запрос раз в сутки шлёт Cloud Scheduler"
  local resp; resp=$(cleanup_call)
  echo "    $resp"
  check "ответ 200: очищена одна загрузка, удалено $done_rows строк" \
    [ "${resp%%;*}" = "200 очистка промежуточной таблицы: удалено загрузок 1, строк $done_rows, пропущено из-за параллельных запусков 0" ]
  check "строк загрузки wh-abandoned в промежуточной таблице нет" [ "$(staged 900001 920000)" = 0 ]
  check "экземпляр $inst и его запуски удалены из JobRepository" \
    [ "$(sql "SELECT (SELECT count(*) FROM batch_job_instance WHERE job_instance_id = $inst) || '|' || (SELECT count(*) FROM batch_job_execution WHERE job_instance_id = $inst)")" = "0|0" ]
  check "загрузка wh-young моложе 7 дней не тронута: 2 000 строк, экземпляр $yinst на месте" \
    [ "$(staged 930001 933000)|$(instance_of $fy)" = "2000|$yinst" ]
  check "остатки и отклонённые строки не изменились" \
    [ "$(sql "SELECT count(*) || '|' || sum(productAmount) FROM products")|$(sql "SELECT count(*) FROM products_rejected")" = "$before" ]
  docker compose --profile service logs --no-log-prefix loader > logs/s18-loader.log 2>&1
  echo "  Лог сервиса:"
  app_lines s18-loader.log | grep -E 'Очистка|очистки'
  echo "  Повторный вызов:"
  resp=$(cleanup_call)
  echo "    $resp"
  check "ответ 200, удалять нечего" \
    [ "${resp%%;*}" = "200 очистка промежуточной таблицы: удалено загрузок 0, строк 0, пропущено из-за параллельных запусков 0" ]
  echo "  Тот же файл wh-abandoned снова, например сообщение переотправили из топика недоставленных:"
  resp=$(push_one generated/wh-abandoned/2026-12-04_1.csv)
  echo "    $resp"
  check "ответ 200, новый экземпляр задания $(instance_of $f) вместо $inst, файл прочитан с первой строки: 20 000" \
    [ "${resp%% *}|$(last_read $f)" = "200|20000" -a "$(instance_of $f)" != "$inst" ]
  check "в остатках все 20 000 строк файла, сумма как в файле, промежуточная таблица пуста" \
    [ "$(rows 900001 920000 wh-abandoned)|$(amount_sum wh-abandoned)|$(staged 900001 920000)" = "20000|$(file_sum generated/wh-abandoned/2026-12-04_1.csv)|0" ]
  steps_of $f
  docker compose --profile service logs --no-log-prefix loader > logs/s18-loader.log 2>&1
  docker compose --profile service stop loader > /dev/null 2>&1
}

scenario19() {
  echo; echo "== 19. Версии файла нет: событие о файле пришло, а файла в хранилище нет — склад wh-missing"
  docker compose up -d --wait postgresdb > /dev/null 2>&1
  local today; today=$(sql "SELECT (now() AT TIME ZONE 'Europe/Moscow')::date")
  local missing=file:/data/wh-missing/${today}_1.csv
  echo "  Режим cli, файла $missing нет:"
  run_app s19a.log app --inputFile=$missing; local rc=$?
  check "код выхода 1" [ $rc -eq 1 ]
  check "итог FILE_NOT_FOUND, загрузка не начата" grep -q 'FILE_NOT_FOUND, код выхода 1, HTTP 400' logs/s19a.log
  check "запуска в JobRepository нет" [ -z "$(status_of $missing 1)" ]
  echo "  Режим service, push-запрос о том же файле:"
  docker compose --profile service up -d --wait loader > /dev/null 2>&1
  local resp; resp=$(push_one wh-missing/${today}_1.csv)
  echo "    $resp"
  check "ответ 400 FILE_NOT_FOUND: сообщение не подтверждено, Pub/Sub доставит его ещё раз" \
    [ "${resp%%:*}" = "400 FILE_NOT_FOUND" ]
  echo "  После лимита доставок такое сообщение уходит в топик недоставленных на разбор, как BAD_NAME и FUTURE_DATE."
  echo "  Настоящей подписки Pub/Sub в POC нет, поэтому поведение после лимита доставок не проверяется."
  docker compose --profile service logs --no-log-prefix loader > logs/s19-loader.log 2>&1
  docker compose --profile service stop loader > /dev/null 2>&1
}

echo "Прогон $(date '+%Y-%m-%d %H:%M:%S %z'), $(docker compose version)"
if [[ $# -gt 0 ]]; then
  "scenario$1"
else
  docker compose --profile service down -v > /dev/null 2>&1
  docker compose up -d --wait postgresdb 2>&1 | tail -1
  echo "Генерация файлов:"; ./scripts/generate-data.sh
  for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19; do "scenario$n"; done
fi
echo
echo "Прогон занял $((($(date +%s) - T0) / 60)) мин, из них ожидание свободного CPU $(((${QUIET_BUDGET:-600} - QUIET_LEFT) / 60)) мин"
if [ $FAILS -eq 0 ]; then echo "ИТОГ: все проверки OK"; else echo "ИТОГ: проверок с ошибкой — $FAILS"; fi
exit $FAILS
