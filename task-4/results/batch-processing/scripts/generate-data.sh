#!/usr/bin/env bash
# Большие файлы отчётов для сценариев 5 и 7 → data/generated/ (в git не входят).
#   ./scripts/generate-data.sh            — все файлы
#   ./scripts/generate-data.sh fix-10000  — исправленная версия warehouse-10000.csv для сценария 5
set -euo pipefail
cd "$(dirname "$0")/.."
out=data/generated
mkdir -p "$out"

# gen <файл> <первый productId> <число строк> [битые строки с..по]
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

# Сценарий 5: 10 000 строк, в строках 7001–7012 остаток не число — 12 ошибок при лимите пропусков 10.
gen "$out/warehouse-10000.csv" 100001 10000 7001 7012
# Сценарий 7: файл на 2 000 строк, 20 файлов для параллельной загрузки, файл за сутки — 400 000 строк.
gen "$out/perf-2000.csv" 200001 2000
for i in $(seq -w 1 20); do
  gen "$out/parallel-2000-$i.csv" $((300001 + (10#$i - 1) * 2000)) 2000
done
gen "$out/perf-400000.csv" 1000001 400000
ls -la "$out" | awk 'NR > 1 { print "  " $5 "\t" $9 }'
