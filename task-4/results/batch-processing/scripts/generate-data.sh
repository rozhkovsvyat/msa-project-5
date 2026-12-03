#!/usr/bin/env bash
# Большие файлы отчётов для сценариев → data/generated/ (в git не входят).
#   ./scripts/generate-data.sh            — все файлы
#   ./scripts/generate-data.sh fix-10000  — исправленная версия warehouse-10000.csv по тому же пути (сценарий 5)
set -euo pipefail
cd "$(dirname "$0")/.."
out=data/generated
mkdir -p "$out"

# gen <файл> <первый productId> <число строк> [битые строки с..по]
# Артикулы 500000 + productId в справочнике loyality_data не встречаются: поиск идёт, но ничего не находит.
gen() {
  local file=$1 start=$2 count=$3 bad_from=${4:-0} bad_to=${5:-0}
  awk -v s="$start" -v n="$count" -v bf="$bad_from" -v bt="$bad_to" 'BEGIN {
    srand(s);
    for (i = 1; i <= n; i++) {
      id = s + i - 1;
      amount = (i >= bf && i <= bt) ? "n/a" : int(rand() * 1000);
      printf "%d,%d,item_%d,%s,%s\n", id, 500000 + id, id, amount, (rand() < 0.5 ? "Loyality_on" : "Loyality_off");
    }
  }' > "$file"
}

if [[ ${1:-} == fix-10000 ]]; then
  gen "$out/warehouse-10000.csv" 100001 10000
  echo "исправлен $out/warehouse-10000.csv"
  exit 0
fi

# Сценарий 5: 10 000 строк, в строках 7001–7012 остаток не число — 12 ошибок при лимите 10.
gen "$out/warehouse-10000.csv" 100001 10000 7001 7012
# Сценарии 7–9: файлы на 100 000 строк для прерывания загрузки (kill, SIGTERM, обрыв соединения).
gen "$out/kill-100000.csv" 2000001 100000
gen "$out/stop-100000.csv" 2100001 100000
gen "$out/conn-100000.csv" 2200001 100000
# Сценарий 10: файл на 100 000 строк для зависшего процесса (docker pause).
gen "$out/pause-100000.csv" 2300001 100000
# Сценарий 11: 20 файлов по 2 000 строк для одновременной загрузки в одном процессе,
# два файла на 20 000 строк для двух одновременных перезапусков одной прерванной загрузки,
# файлы для ответа 503: обрыв соединения и остановка сервиса во время запроса, запрос во время остановки.
for i in $(seq -w 1 20); do
  gen "$out/parallel-2000-$i.csv" $((300001 + (10#$i - 1) * 2000)) 2000
done
gen "$out/race-conn-20000.csv" 400001 20000
gen "$out/race-stop-20000.csv" 420001 20000
gen "$out/svc-conn-20000.csv" 440001 20000
gen "$out/svc-stop-20000.csv" 460001 20000
gen "$out/svc-late-2000.csv" 480001 2000
# Сценарий 12: файл на 2 000 строк и файл на 400 000 строк — суточный объём одним файлом.
gen "$out/perf-2000.csv" 200001 2000
gen "$out/perf-400000.csv" 1000001 400000
for f in "$out"/*.csv; do printf '  %10d  %s\n' "$(wc -c < "$f")" "${f#"$out"/}"; done
