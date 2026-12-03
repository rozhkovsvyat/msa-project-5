#!/usr/bin/env bash
# Сравнение размеров чанка на файле 400 000 строк (урок 5: нагрузочный тест нескольких chunk на одних данных).
# Перед каждым прогоном строки файла удаляются из products, чтобы все прогоны вставляли, а не обновляли.
#   ./scripts/chunk-benchmark.sh 100 500 2000 5000
set -uo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
src=data/generated/perf-400000.csv
[ -f "$src" ] || ./scripts/generate-data.sh > /dev/null
sql() { docker compose exec -T postgresdb psql -U postgres -d productsdb -At -c "$1"; }

printf '%-7s %-10s %-9s %-11s %-12s %s\n' chunk статус коммитов время_мс строк/с пик_МиБ
for chunk in "$@"; do
  file=data/generated/bench-c$chunk.csv
  cp "$src" "$file"
  sql "DELETE FROM products WHERE productId BETWEEN 1000001 AND 1400000" > /dev/null
  name=msa5-task4-bench-$chunk peak=0
  docker rm -f $name > /dev/null 2>&1
  docker compose run -d --name $name -e SPRING_MAIN_BANNER_MODE=off -e PRODUCT_IMPORT_CHUNK_SIZE=$chunk app \
    --inputFile=file:/data/generated/bench-c$chunk.csv > /dev/null 2>&1
  while [ "$(docker inspect -f '{{.State.Running}}' $name 2>/dev/null)" = true ]; do
    mem=$(docker stats --no-stream --format '{{.MemUsage}}' $name 2>/dev/null \
      | awk '{ v = $1; u = v; gsub(/[0-9.]/, "", u); gsub(/[A-Za-z]/, "", v);
               if (u == "GiB") v *= 1024; else if (u == "KiB") v /= 1024; printf "%d", v }')
    [ -n "$mem" ] && [ "$mem" -gt "$peak" ] && peak=$mem
    sleep 1
  done
  docker logs $name > logs/bench-c$chunk.log 2>&1; docker rm $name > /dev/null
  row=$(sql "SELECT e.status, s.commit_count, round(extract(epoch FROM e.end_time - e.start_time) * 1000)
             FROM batch_job_execution e JOIN batch_step_execution s USING (job_execution_id)
             JOIN batch_job_execution_params p USING (job_execution_id)
             WHERE p.parameter_value = 'file:/data/generated/bench-c$chunk.csv' ORDER BY 1 DESC LIMIT 1")
  IFS='|' read -r status commits ms <<< "$row"
  printf '%-7s %-10s %-9s %-11s %-12s %s\n' "$chunk" "$status" "$commits" "$ms" "$(( 400000 * 1000 / ms ))" "$peak"
  rm -f "$file"
done
