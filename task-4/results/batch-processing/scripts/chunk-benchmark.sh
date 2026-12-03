#!/usr/bin/env bash
# Сравнение размеров чанка на одном файле 400 000 строк (урок 5: нагрузочный тест нескольких chunk на одних данных).
# RUNS кругов (по умолчанию 3), в каждом круге все размеры чанка по очереди: если нагрузка на ПК меняется,
# она задевает все размеры поровну. В итоговой таблице медиана и разброс по кругам.
# Перед каждым прогоном строки файла удаляются из products, поэтому каждый прогон вставляет новые строки.
# Перед каждым прогоном скрипт ждёт до 2 мин, пока другие контейнеры Docker на хосте займут меньше двух ядер,
# и пишет их загрузку до и после прогона.
#   ./scripts/chunk-benchmark.sh 100 500 2000 5000 2>&1 | tee chunk-benchmark.log
set -uo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
eval "$(grep -E '^[A-Z_]+=' .env | tr -d '\r')"
RUNS=${RUNS:-3}
src=data/generated/perf-400000.csv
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
    | awk '$1 !~ /^msa5-task4-/ { gsub(/%/, "", $2); s += $2 } END { printf "%d", s }'
}
quiet_host() {
  for _ in $(seq 12); do
    LOAD=$(other_cpu); [ "$LOAD" -lt 200 ] && return
    sleep 10
  done
}
median() { sort -n | awk '{ v[NR] = $1 } END { print v[int((NR + 1) / 2)] }'; }

echo "Прогон $(date '+%Y-%m-%d %H:%M:%S %z'): файл 400 000 строк, $RUNS круга по всем размерам чанка, контейнер 1 vCPU и 512 МиБ"
echo "Запись чанка — время записи из лога, делённое на число коммитов. Другие_CPU — загрузка хоста другими контейнерами Docker"
echo "до и после прогона, в процентах одного ядра."
printf '%-5s %-6s %-10s %-9s %-9s %-8s %-8s %-15s %s\n' круг chunk статус коммитов время_мс строк/с пик_МиБ запись_чанка_мс другие_CPU
declare -A times peaks writes commits_of
for run in $(seq "$RUNS"); do
  for chunk in "$@"; do
    file=data/generated/bench-c$chunk-r$run.csv name=msa5-task4-bench-$chunk-$run peak=0
    cp "$src" "$file"
    sql "DELETE FROM products WHERE productId BETWEEN 1000001 AND 1400000" > /dev/null
    docker rm -f "$name" > /dev/null 2>&1
    quiet_host; before=$LOAD
    docker compose run -d --name "$name" -e SPRING_MAIN_BANNER_MODE=off -e PRODUCT_IMPORT_CHUNK_SIZE="$chunk" app \
      --inputFile="file:/data/generated/bench-c$chunk-r$run.csv" > /dev/null 2>&1
    while [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ]; do
      m=$(mem_mib "$name"); [ -n "$m" ] && [ "$m" -gt "$peak" ] && peak=$m
      sleep 1
    done
    after=$(other_cpu)
    docker logs "$name" > "logs/bench-c$chunk-r$run.log" 2>&1; docker rm "$name" > /dev/null
    row=$(sql "SELECT e.status, s.commit_count, round(extract(epoch FROM e.end_time - e.start_time) * 1000)
               FROM batch_job_execution e JOIN batch_step_execution s USING (job_execution_id)
               JOIN batch_job_execution_params p USING (job_execution_id)
               WHERE p.parameter_value = 'file:/data/generated/bench-c$chunk-r$run.csv' ORDER BY 1 DESC LIMIT 1")
    IFS='|' read -r status commits ms <<< "$row"
    write_ms=$(grep -oE 'запись [0-9]+ мс' "logs/bench-c$chunk-r$run.log" | grep -oE '[0-9]+')
    per_chunk=$(awk -v w="$write_ms" -v c="$commits" 'BEGIN { printf "%.1f", w / c }')
    printf '%-5s %-6s %-10s %-9s %-9s %-8s %-8s %-15s %s\n' "$run" "$chunk" "$status" "$commits" "$ms" \
      "$(( 400000 * 1000 / ms ))" "$peak" "$per_chunk" "$before → $after"
    times[$chunk]+="$ms "; peaks[$chunk]+="$peak "; writes[$chunk]+="$per_chunk "; commits_of[$chunk]=$commits
    rm -f "$file"
  done
done
echo
echo "Медиана по $RUNS кругам:"
printf '%-6s %-9s %-11s %-15s %-8s %-8s %s\n' chunk коммитов медиана_мс разброс_мс строк/с пик_МиБ запись_чанка_мс
for chunk in "$@"; do
  m=$(tr ' ' '\n' <<< "${times[$chunk]}" | grep . | median)
  lo=$(tr ' ' '\n' <<< "${times[$chunk]}" | grep . | sort -n | head -1)
  hi=$(tr ' ' '\n' <<< "${times[$chunk]}" | grep . | sort -n | tail -1)
  pk=$(tr ' ' '\n' <<< "${peaks[$chunk]}" | grep . | sort -n | tail -1)
  wm=$(tr ' ' '\n' <<< "${writes[$chunk]}" | grep . | median)
  printf '%-6s %-9s %-11s %-15s %-8s %-8s %s\n' "$chunk" "${commits_of[$chunk]}" "$m" "$lo–$hi" "$(( 400000 * 1000 / m ))" "$pk" "$wm"
done
