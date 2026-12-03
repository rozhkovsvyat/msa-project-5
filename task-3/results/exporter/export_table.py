"""Ежедневная выгрузка одной таблицы PostgreSQL в CSV для хранилища аналитиков.

Окно выгрузки — полуинтервал [конец − 1 сутки; конец). Конец — последняя граница отчётных
суток (EXPORT_CUTOFF в поясе EXPORT_TZ), не позже момента запуска. Строка попадает в окно по
колонке EXPORT_TS_COLUMN (по умолчанию updated_at), поэтому каждая версия строки уходит ровно
в одну ежедневную выгрузку. Запуск с опозданием, повтор после сбоя и ручной перезапуск
выгружают то же окно и перезаписывают тот же файл.

Результат: <EXPORT_DIR>/<таблица>/dt=<дата конца окна>/<таблица>.csv и рядом _SUCCESS
(JSON: окно, число строк, размер, sha256). Файл сначала пишется во временный и
переименовывается, поэтому читатель никогда не видит недописанный CSV.

Подключение к БД — стандартные переменные libpq: PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD.
"""
import hashlib
import json
import os
import resource
import sys
import time
from datetime import datetime, time as dtime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

import psycopg
from psycopg import sql


def log(event: str, **fields) -> None:
    now = datetime.now(ZoneInfo(os.environ.get("EXPORT_TZ", "UTC")))
    record = {"ts": now.isoformat(timespec="seconds"), "event": event, **fields}
    print(json.dumps(record, ensure_ascii=False, default=str), flush=True)


def window_end(now: datetime, cutoff: dtime, tz: ZoneInfo) -> datetime:
    """Последняя граница отчётных суток, не позже now."""
    local_now = now.astimezone(tz)
    end = datetime.combine(local_now.date(), cutoff, tzinfo=tz)
    if end > local_now:
        end = datetime.combine(local_now.date() - timedelta(days=1), cutoff, tzinfo=tz)
    return end


def main() -> int:
    table = os.environ.get("EXPORT_TABLE", "shipments")
    ts_column = os.environ.get("EXPORT_TS_COLUMN", "updated_at")
    tz = ZoneInfo(os.environ.get("EXPORT_TZ", "Europe/Moscow"))
    cutoff = dtime.fromisoformat(os.environ.get("EXPORT_CUTOFF", "20:00"))
    export_dir = Path(os.environ.get("EXPORT_DIR", "/exports"))
    connect_timeout = int(os.environ.get("EXPORT_CONNECT_TIMEOUT", "10"))

    override = os.environ.get("EXPORT_WINDOW_END")  # ручная догрузка пропущенных суток
    end = datetime.fromisoformat(override).astimezone(tz) if override else window_end(datetime.now(tz), cutoff, tz)
    start = end - timedelta(days=1)

    target_dir = export_dir / table / f"dt={end.date().isoformat()}"
    target = target_dir / f"{table}.csv"
    marker = target_dir / "_SUCCESS"
    log("export_started", table=table, column=ts_column, window_start=start.isoformat(),
        window_end=end.isoformat(), target=str(target), pod=os.environ.get("HOSTNAME"))

    started = time.monotonic()
    target_dir.mkdir(parents=True, exist_ok=True)
    marker.unlink(missing_ok=True)  # пока выгрузка не закончена, окно не считается готовым
    tmp = target.with_name(f".{target.name}.{os.getpid()}.tmp")
    query = sql.SQL(
        "COPY (SELECT * FROM {table} WHERE {col} >= {start} AND {col} < {end} ORDER BY {col}) "
        "TO STDOUT WITH (FORMAT csv, HEADER)"
    ).format(table=sql.Identifier(table), col=sql.Identifier(ts_column),
             start=sql.Literal(start), end=sql.Literal(end))

    digest = hashlib.sha256()
    size = 0
    try:
        with psycopg.connect(connect_timeout=connect_timeout, application_name="shipments-export") as conn:
            conn.read_only = True
            with conn.cursor() as cur, open(tmp, "wb") as out:
                with cur.copy(query) as copy:
                    for block in copy:  # поток блоками: память не зависит от числа строк
                        out.write(block)
                        digest.update(block)
                        size += len(block)
                rows = cur.rowcount
                out.flush()
                os.fsync(out.fileno())
        os.replace(tmp, target)
    except Exception as exc:
        tmp.unlink(missing_ok=True)
        log("export_failed", table=table, error=type(exc).__name__, message=str(exc).strip(),
            duration_s=round(time.monotonic() - started, 2))
        return 1

    manifest = {
        "table": table, "column": ts_column,
        "window_start": start.isoformat(), "window_end": end.isoformat(),
        "rows": rows, "bytes": size, "sha256": digest.hexdigest(),
        "exported_at": datetime.now(tz).isoformat(timespec="seconds"),
    }
    marker_tmp = marker.with_name("._SUCCESS.tmp")
    marker_tmp.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(marker_tmp, marker)

    log("export_finished", **manifest, duration_s=round(time.monotonic() - started, 2),
        max_rss_mb=round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024, 1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
