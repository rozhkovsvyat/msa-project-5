#!/usr/bin/env bash
# Проверки плана задания 2. Нужны Docker и bash; для шага 3 — kubectl и тестовый кластер.
#   1. Запрос прайс-листа на синтетической БД по верхним границам задания: время, строки, пик памяти.
#   2. Правила оповещений из PLAN.md — promtool check rules и тесты alerts.test.yml.
#   3. Манифест CronJob из PLAN.md — kubectl apply --dry-run=server.
# Запуск: KUBECONFIG=<конфиг тестового кластера> ./run-checks.sh > run-checks.log 2>&1
set -euo pipefail
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
HERE=$(pwd -W 2>/dev/null || pwd)   # Git Bash на Windows отдаёт путь для Docker как D:/...
NET=price-list-check
PG=price-list-check-pg

extract_yaml() {  # n-й блок ```yaml из PLAN.md
  awk -v n="$1" '/^```yaml$/{c++; inb=(c==n); next} /^```$/{inb=0; next} inb' ../PLAN.md
}
cleanup() { docker rm -f "$PG" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "=== 1. Запрос прайс-листа на синтетических данных ($(date -u +%Y-%m-%dT%H:%MZ)) ==="
cleanup
docker network create "$NET" >/dev/null
docker run -d --name "$PG" --network "$NET" -e POSTGRES_PASSWORD=check -e POSTGRES_DB=shop \
  -v "$HERE/schema-seed.sql:/docker-entrypoint-initdb.d/01.sql:ro" postgres:16-alpine >/dev/null
until docker exec "$PG" pg_isready -h 127.0.0.1 -U postgres -d shop >/dev/null 2>&1; do sleep 1; done
docker exec "$PG" psql -U postgres -d shop -c "select version();" -tA
docker exec "$PG" psql -U postgres -d shop -c "select (select count(*) from products) as products,
  (select count(*) from products where is_active) as active_products, (select count(*) from categories) as categories,
  (select count(*) from clients) as clients, (select count(*) from client_prices) as client_prices;"
docker run --rm --network "$NET" -e DSN="host=$PG dbname=shop user=postgres password=check" \
  -v "$HERE:/check:ro" python:3.12-slim \
  sh -c "pip install -q --root-user-action=ignore 'psycopg[binary]==3.3.9' >/dev/null 2>&1 && python /check/gen_check.py"

echo
echo "=== 2. Правила оповещений из PLAN.md: promtool check rules, promtool test rules ==="
extract_yaml 2 > alerts.extracted.yml
promtool() { docker run --rm -v "$HERE:/w:ro" -w /w --entrypoint promtool prom/prometheus:v3.16.0 "$@"; }
promtool --version | head -1
promtool check rules alerts.extracted.yml
promtool test rules alerts.test.yml
rm -f alerts.extracted.yml

echo
echo "=== 3. Манифест CronJob из PLAN.md: kubectl apply --dry-run=server ==="
# Только на явно указанном тестовом кластере: текущий контекст kubectl может смотреть в рабочий.
if [ -n "${KUBECONFIG:-}" ] && command -v kubectl >/dev/null && kubectl version >/dev/null 2>&1; then
  echo "контекст: $(kubectl config current-context)"
  kubectl version | grep -i server
  # namespace pricing на тестовом кластере может не быть — проверяем в default
  extract_yaml 1 | sed 's/namespace: pricing/namespace: default/' | kubectl apply --dry-run=server -f -
else
  echo "KUBECONFIG тестового кластера не задан — шаг пропущен"
fi
