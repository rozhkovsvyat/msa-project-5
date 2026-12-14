#!/bin/sh
# Учётка задачи выгрузки: только чтение. Пароль приходит из секрета analytics-db.
set -e
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
     -v export_password="$EXPORT_DB_PASSWORD" <<'SQL'
CREATE ROLE analytics_export LOGIN PASSWORD :'export_password';
GRANT CONNECT ON DATABASE logistics TO analytics_export;
GRANT USAGE ON SCHEMA public TO analytics_export;
GRANT SELECT ON clients, drivers, vehicles, shipments, shipment_events TO analytics_export;
ALTER ROLE analytics_export SET default_transaction_read_only = on;
SQL
