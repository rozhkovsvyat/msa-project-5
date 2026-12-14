#!/bin/sh
# Разовая настройка Kibana (контейнер kibana-setup, ADR-007): представление данных batch-* для логов сервиса загрузки,
# сохранённый поиск и дашборд. Объекты импортируются из kibana-objects.ndjson с заменой, повторный запуск безопасен.
set -eu
KB="${KIBANA_URL:-http://kibana:5601}"

echo "Импорт объектов Kibana"
curl --fail-with-body -sS -X POST "$KB/api/saved_objects/_import?overwrite=true" -H 'kbn-xsrf: true' \
  --form file=@/setup/kibana-objects.ndjson
echo
echo "Представление данных по умолчанию — batch-logs"
curl --fail-with-body -sS -X POST "$KB/api/data_views/default" -H 'kbn-xsrf: true' -H 'Content-Type: application/json' \
  -d '{"data_view_id": "batch-logs", "force": true}'
echo
echo "Kibana настроена"
