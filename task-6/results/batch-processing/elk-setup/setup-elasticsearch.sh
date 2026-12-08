#!/bin/sh
# Разовая настройка Elasticsearch до первого события (контейнер es-setup, ADR-007):
# политики хранения ILM, общий явный маппинг, шаблоны двух потоков данных. Повторный запуск безопасен: PUT заменяет объект.
set -eu
ES="${ES_URL:-http://elasticsearch:9200}"

put() {
  printf 'PUT %s ... ' "$1"
  curl --fail-with-body -sS -X PUT "$ES/$1" -H 'Content-Type: application/json' --data-binary "@/setup/$2"
  echo
}

put _ilm/policy/batch-app-7d ilm-batch-app-7d.json
put _ilm/policy/batch-errors-30d ilm-batch-errors-30d.json
put _component_template/batch-logs-mappings component-batch-logs-mappings.json
put _index_template/batch-app index-template-batch-app.json
put _index_template/batch-errors index-template-batch-errors.json
echo "Elasticsearch настроен"
