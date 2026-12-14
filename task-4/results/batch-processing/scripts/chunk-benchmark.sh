#!/usr/bin/env bash
# Сравнение размеров чанка на одном файле 400 000 строк (урок 5: нагрузочный тест нескольких chunk на одних данных).
# RUNS кругов (по умолчанию 3), в каждом круге все размеры чанка по очереди: если нагрузка на ПК меняется,
# она задевает все размеры поровну. В итоговой таблице медиана и разброс по кругам.
# Каждый прогон грузит копию файла как отдельный склад wh-bench-c<чанк>-r<круг>, поэтому вставляет новые строки
# и в промежуточную таблицу, и в остатки. Время задания включает шаг применения: он один на файл и от чанка не зависит.
# Перед каждым прогоном скрипт ждёт, пока другие контейнеры Docker на хосте займут меньше двух ядер
# (за весь замер не дольше QUIET_BUDGET секунд, по умолчанию 600), и пишет их загрузку до и после прогона.
# Логи прогонов — logs/<TAG>-c<чанк>-r<круг>.log, TAG по умолчанию bench.
# Возможностей bash 4 скрипт не использует.
#   ./scripts/chunk-benchmark.sh 100 500 2000 5000 2>&1 | tee chunk-benchmark.log
set -uo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
eval "$(grep -E '^[A-Z_]+=' .env | tr -d '\r')"
RUNS=${RUNS:-3}
TAG=${TAG:-bench}
QUIET_LEFT=${QUIET_BUDGET:-600}
# Имя compose-проекта: COMPOSE_PROJECT_NAME переопределяет имя из compose-файла (msa5-task4).
PROJ=${COMPOSE_PROJECT_NAME:-msa5-task4}
src=data/generated/wh-perf-400k/2026-12-04_1.csv
[ -f "$src" ] || ./scripts/generate-data.sh > /dev/null
mkdir -p logs
sql() { docker compose exec -T postgresdb psql -U "$POSTGRESDB_USER" -d "$POSTGRESDB_DATABASE" -At -c "$1"; }
mem_mib() {
  docker stats --no-stream --format '{{.MemUsage}}' "$1" 2>/dev/null \
    | awk '{ v = $1; u = v; gsub(/[0-9.]/, "", u); gsub(/[A-Za-z]/, "", v);
             if (u == "GiB") v *= 1024; else if (u == "KiB") v /= 1024; printf "%d", v }'
}
other_cpu() {
  docker stats --no-stream --format '{{.Name}} {{.CPUPerc}}' 2>/dev/null \
    | awk -v pre="^$PROJ-" '$1 !~ pre { gsub(/%/, "", $2); s += $2 } END { printf "%d", s }'
}
quiet_host() {
  LOAD=$(other_cpu)
  while [ "$LOAD" -ge 200 ] && [ "$QUIET_LEFT" -gt 0 ]; do
    sleep 10; QUIET_LEFT=$((QUIET_LEFT - 10))
    LOAD=$(other_cpu)
  done
}
median() { sort -n | awk '{ v[NR] = $1 } END { print v[int((NR + 1) / 2)] }'; }
# col <chunk> <номер колонки> — значения колонки по всем кругам этого размера чанка из файла результатов.
col() { awk -v c="$1" -v k="$2" '$1 == c { print $k }' "$results"; }

echo "Прогон $(date '+%Y-%m-%d %H:%M:%S %z'): файл 400 000 строк, кругов: $RUNS, в каждом все размеры чанка, контейнер 1 vCPU и 512 МиБ"
echo "Запись чанка — время записи в промежуточную таблицу из лога, делённое на число коммитов шага загрузки. Другие_CPU — загрузка хоста другими контейнерами Docker"
echo "до и после прогона, в процентах одного ядра."
printf '%-5s %-6s %-10s %-9s %-9s %-8s %-8s %-15s %s\n' круг chunk статус коммитов время_мс строк/с пик_МиБ запись_чанка_мс другие_CPU
results=logs/$TAG-results.txt
: > "$results"
for run in $(seq "$RUNS"); do
  for chunk in "$@"; do
    obj=generated/wh-bench-c$chunk-r$run/2026-12-04_1.csv name=${PROJ}-bench-$chunk-$run peak=0
    mkdir -p "$(dirname "data/$obj")"; cp "$src" "data/$obj"
    docker rm -f "$name" > /dev/null 2>&1
    quiet_host; before=$LOAD
    docker compose run -d --name "$name" -e SPRING_MAIN_BANNER_MODE=off -e PRODUCT_IMPORT_CHUNK_SIZE="$chunk" app \
      --inputFile="file:/data/$obj" > /dev/null 2>&1
    while [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ]; do
      m=$(mem_mib "$name"); [ -n "$m" ] && [ "$m" -gt "$peak" ] && peak=$m
      sleep 1
    done
    after=$(other_cpu)
    docker logs "$name" > "logs/$TAG-c$chunk-r$run.log" 2>&1; docker rm "$name" > /dev/null
    row=$(sql "SELECT e.status, s.commit_count, round(extract(epoch FROM e.end_time - e.start_time) * 1000)
               FROM batch_job_execution e JOIN batch_step_execution s USING (job_execution_id)
               JOIN batch_job_execution_params p USING (job_execution_id)
               WHERE p.parameter_value = 'file:/data/$obj' AND s.step_name = 'loadStep' ORDER BY 1 DESC LIMIT 1")
    IFS='|' read -r status commits ms <<< "$row"
    write_ms=$(grep -oE 'запись в промежуточную таблицу [0-9]+ мс' "logs/$TAG-c$chunk-r$run.log" | grep -oE '[0-9]+')
    per_chunk=$(awk -v w="$write_ms" -v c="$commits" 'BEGIN { printf "%.1f", w / c }')
    printf '%-5s %-6s %-10s %-9s %-9s %-8s %-8s %-15s %s\n' "$run" "$chunk" "$status" "$commits" "$ms" \
      "$(( 400000 * 1000 / ms ))" "$peak" "$per_chunk" "$before → $after"
    echo "$chunk $ms $peak $per_chunk $commits" >> "$results"
    rm -rf "$(dirname "data/$obj")"
  done
done
echo
echo "По всем кругам (их $RUNS): время и запись чанка — медиана, пик памяти — максимум из кругов."
printf '%-6s %-9s %-11s %-15s %-8s %-12s %s\n' chunk коммитов медиана_мс разброс_мс строк/с пик_МиБ_макс запись_чанка_мс
for chunk in "$@"; do
  m=$(col "$chunk" 2 | median)
  lo=$(col "$chunk" 2 | sort -n | head -1)
  hi=$(col "$chunk" 2 | sort -n | tail -1)
  pk=$(col "$chunk" 3 | sort -n | tail -1)
  wm=$(col "$chunk" 4 | median)
  printf '%-6s %-9s %-11s %-15s %-8s %-12s %s\n' "$chunk" "$(col "$chunk" 5 | tail -1)" "$m" "$lo–$hi" "$(( 400000 * 1000 / m ))" "$pk" "$wm"
done
echo "Ожидание свободного CPU за замер: $(((${QUIET_BUDGET:-600} - QUIET_LEFT) / 60)) мин"
