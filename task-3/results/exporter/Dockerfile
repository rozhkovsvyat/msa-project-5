# Образ задачи выгрузки: python:3.12-slim + psycopg 3, без root.
# Сборка: docker build -t shipments-export:1.0.0 task-3/results/exporter
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
 && useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin exporter

COPY export_table.py .

USER 10001
ENTRYPOINT ["python", "/app/export_table.py"]
