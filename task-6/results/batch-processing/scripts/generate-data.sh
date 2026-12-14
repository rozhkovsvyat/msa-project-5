#!/usr/bin/env bash
# Файлы отчётов для сценариев → data/generated/<склад>/<ГГГГ-ММ-ДД>_<смена>.csv (в git не входят).
# Прогон задания 6 использует только wh-big (сценарий 14); остальные файлы — сценарии задания 5.
# Склад — каталог файла, дата и смена — имя файла, как задаёт ERP при сохранении в бакет.
set -euo pipefail
cd "$(dirname "$0")/.."
out=data/generated

# gen <склад/дата_смена> <первый productId> <число строк> [битые строки с..по] [зерно случайных остатков]
# Артикулы 500000 + productId в справочнике loyality_data не встречаются: поиск идёт, но ничего не находит.
gen() {
  local file=$out/$1.csv start=$2 count=$3 bad_from=${4:-0} bad_to=${5:-0} seed=${6:-$2}
  mkdir -p "$(dirname "$file")"
  awk -v s="$start" -v n="$count" -v bf="$bad_from" -v bt="$bad_to" -v seed="$seed" 'BEGIN {
    srand(seed);
    for (i = 1; i <= n; i++) {
      id = s + i - 1;
      amount = (i >= bf && i <= bt) ? "n/a" : int(rand() * 1000);
      printf "%d,%d,item_%d,%s,%s\n", id, 500000 + id, id, amount, (rand() < 0.5 ? "Loyality_on" : "Loyality_off");
    }
  }' > "$file"
}

rm -rf "$out"
# Обычные отчёты смены: 2 000 строк — размер из требования Н1.
for i in 1 2 3 4 5 6; do
  gen "wh-perf-$i/2026-12-05_1" $((10001 + (i - 1) * 2000)) 2000
done
# Ошибка данных: в строках 1001–1012 остаток не число — 12 ошибок при лимите 10 → DATA_ERROR, тревога ImportJobFailed.
gen wh-bad/2026-12-05_1 30001 2000 1001 1012
# Медленная загрузка: тот же объём, БД замедлена триггером в сценарии → тревога ImportJobSlow.
gen wh-slow/2026-12-05_1 40001 2000
# Большой файл в норме: 400 000 строк — суточный отчёт крупного склада (задание 4, сценарий 12). Задание идёт дольше 30 с,
# но время на 2 000 строк в норме — тревоги ImportJobSlow нет.
gen wh-big/2026-12-05_1 100001 400000
(cd "$out" && find . -name '*.csv' | sort | while read -r f; do printf '  %10d  %s\n' "$(wc -c < "$f")" "${f#./}"; done)