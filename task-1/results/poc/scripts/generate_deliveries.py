"""Файлы статусов доставок за день — как их выкладывает служба доставки (1 млн строк, ~44 МБ).

  python generate_deliveries.py <каталог>

2026-12-01 — обычный день, 3 % недоставленных;
2026-12-02 — проблемный день, 9 % недоставленных (выше порога 5 %, ветка инцидентов);
2026-12-03 — битый файл: строки с неизвестным статусом (ошибка данных, повтор не поможет).
"""

import csv
import random
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

ORDERS = 1_000_000
DAYS = {
    "2026-12-01": {"failed": 0.03, "broken": False},
    "2026-12-02": {"failed": 0.09, "broken": False},
    "2026-12-03": {"failed": 0.03, "broken": True},
}

out_dir = Path(sys.argv[1])
out_dir.mkdir(parents=True, exist_ok=True)
for day, spec in DAYS.items():
    rnd = random.Random(day)
    start = datetime.fromisoformat(day).replace(tzinfo=timezone.utc)
    path = out_dir / f"deliveries_{day}.csv"
    tmp = path.with_suffix(".csv.part")
    with tmp.open("w", encoding="utf-8", newline="") as f:
        w = csv.writer(f)
        w.writerow(["order_id", "status", "updated_at"])
        for order_id in range(1, ORDERS + 1):
            r = rnd.random()
            status = "failed" if r < spec["failed"] else "in_transit" if r < spec["failed"] + 0.07 else "delivered"
            if spec["broken"] and order_id % 100_000 == 0:
                status = "lost???"
            ts = start + timedelta(seconds=rnd.randrange(86_400))
            w.writerow([order_id, status, ts.isoformat()])
    tmp.replace(path)
    print(f"{path} {path.stat().st_size} байт")
