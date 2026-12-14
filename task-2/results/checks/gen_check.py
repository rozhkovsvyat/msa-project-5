"""Прогон запроса прайс-листа по всем клиентам синтетической БД: число файлов и строк, время, пик памяти.
Запрос — тот же, что в шаге 2 плана. Выгрузка — CSV через COPY, как у генератора."""
import json
import os
import resource
import time

import psycopg

SELECT = """
  SELECT p.sku, p.name AS product_name, c.name AS category,
         coalesce(cp.price, p.base_price) AS price,
         cp.price IS NOT NULL AS has_client_price
  FROM products p
  JOIN categories c ON c.id = p.category_id
  LEFT JOIN client_prices cp ON cp.product_id = p.id AND cp.client_id = {client_id}
  WHERE p.is_active
  ORDER BY c.name, p.name
"""

out_dir = "/tmp/price-lists"
os.makedirs(out_dir, exist_ok=True)
t0 = time.monotonic()
rows_total = files = bytes_total = 0
with psycopg.connect(os.environ["DSN"]) as conn:
    clients = [r[0] for r in conn.execute("SELECT id FROM clients ORDER BY id")]
    with conn.cursor() as cur:
        for client_id in clients:
            query = f"COPY ({SELECT.format(client_id=int(client_id))}) TO STDOUT WITH (FORMAT csv, HEADER)"
            with open(f"{out_dir}/{client_id}.csv", "wb") as f, cur.copy(query) as copy:
                for block in copy:
                    f.write(block)
                    bytes_total += len(block)
            rows_total += cur.rowcount
            files += 1
    seconds = round(time.monotonic() - t0, 2)
    plan = conn.execute("EXPLAIN (ANALYZE, BUFFERS) " + SELECT.format(client_id=42)).fetchall()

print(json.dumps({"clients": len(clients), "files": files, "rows": rows_total, "bytes": bytes_total,
                  "seconds": seconds,
                  "max_rss_mb": round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024, 1)},
                 ensure_ascii=False))
print("EXPLAIN ANALYZE для клиента 42:")
print("\n".join(r[0] for r in plan))
