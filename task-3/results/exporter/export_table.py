"""Ежедневная выгрузка одной таблицы PostgreSQL в CSV для хранилища аналитиков.

Что выгружается: текущее состояние строк, последнее изменение которых (колонка EXPORT_TS_COLUMN,
по умолчанию updated_at) попало в окно. Промежуточные версии строки за сутки не сохраняются.

Окно: [конец − 1 сутки − нахлёст; конец). Конец — последняя граница отчётных суток
(EXPORT_CUTOFF в поясе EXPORT_TZ) не позже момента запуска. Нахлёст (EXPORT_OVERLAP_MINUTES)
нужен для транзакций, начатых до границы и закоммиченных после снимка: updated_at у них — время
начала транзакции, и без нахлёста такие строки не попали бы ни в одну выгрузку. Строки из нахлёста
приходят повторно и снимаются загрузкой аналитиков по (id, updated_at).

Результат: <EXPORT_DIR>/<таблица>/dt=<дата конца окна>/<таблица>.csv и рядом _SUCCESS (JSON: окно,
число строк, размер, sha256). CSV пишется во временный файл и переименовывается, поэтому читатель
не видит недописанный файл. Повтор за то же окно перезаписывает тот же файл.

Переменные: подключение — стандартные PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD;
перевыпуск — EXPORT_DAYS_BACK (сколько окон назад) или EXPORT_WINDOW_END (конец окна, ISO 8601).

Коды выхода: 0 — успех; 1 — ошибка выполнения (Job повторит запуск); 2 — ошибка настроек
(повтор бессмыслен, Job завершается сразу — podFailurePolicy в манифесте). К ошибке настроек
относятся не только неразбираемые значения: неверные EXPORT_TABLE и EXPORT_TS_COLUMN и недоступный
на запись EXPORT_DIR проверяются до выгрузки и тоже дают код 2.
"""
import hashlib
import json
import os
import resource
import sys
import tempfile
import time
from datetime import datetime, time as dtime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

import psycopg
from psycopg import sql

DEFAULT_TZ = "Europe/Moscow"


class ConfigError(Exception):
    pass


def log(event: str, **fields) -> None:
    try:
        tz = ZoneInfo(os.environ.get("EXPORT_TZ", DEFAULT_TZ))
    except Exception:
        tz = ZoneInfo("UTC")
    record = {"ts": datetime.now(tz).isoformat(timespec="seconds"), "event": event, **fields}
    print(json.dumps(record, ensure_ascii=False, default=str), flush=True)


def window_end(now: datetime, cutoff: dtime, tz: ZoneInfo) -> datetime:
    """Последняя граница отчётных суток, не позже now."""
    local_now = now.astimezone(tz)
    end = datetime.combine(local_now.date(), cutoff, tzinfo=tz)
    if end > local_now:
        end = datetime.combine(local_now.date() - timedelta(days=1), cutoff, tzinfo=tz)
    return end


def load_config() -> dict:
    try:
        tz = ZoneInfo(os.environ.get("EXPORT_TZ", DEFAULT_TZ))
        cutoff = dtime.fromisoformat(os.environ.get("EXPORT_CUTOFF", "20:00"))
        overlap = timedelta(minutes=int(os.environ.get("EXPORT_OVERLAP_MINUTES", "15")))
        days_back = int(os.environ.get("EXPORT_DAYS_BACK", "0"))
        override = os.environ.get("EXPORT_WINDOW_END")
        if override:
            end = datetime.fromisoformat(override)
            end = end.replace(tzinfo=tz) if end.tzinfo is None else end.astimezone(tz)
        else:
            end = window_end(datetime.now(tz), cutoff, tz) - timedelta(days=days_back)
        if overlap < timedelta(0) or days_back < 0:
            raise ValueError("EXPORT_OVERLAP_MINUTES и EXPORT_DAYS_BACK не могут быть отрицательными")
        connect_timeout = int(os.environ.get("EXPORT_CONNECT_TIMEOUT", "10"))
        if connect_timeout <= 0:
            raise ValueError("EXPORT_CONNECT_TIMEOUT должен быть положительным числом секунд")
        return {
            "table": os.environ.get("EXPORT_TABLE", "shipments"),
            "column": os.environ.get("EXPORT_TS_COLUMN", "updated_at"),
            "tz": tz,
            "start": end - timedelta(days=1) - overlap,
            "end": end,
            "export_dir": Path(os.environ.get("EXPORT_DIR", "/exports")),
            "connect_timeout": connect_timeout,
        }
    except Exception as exc:
        raise ConfigError(f"{type(exc).__name__}: {exc}") from exc


def validate(cfg: dict) -> None:
    """Проверка настроек до выгрузки: неверную таблицу, колонку или каталог повтор не исправит.

    Поэтому такие ошибки заканчиваются ConfigError и кодом выхода 2, а не попытками по backoffLimit.
    Недоступность БД сюда не относится: это ошибка выполнения, её ловит вызывающий код как код 1.
    """
    target_dir = cfg["export_dir"] / cfg["table"] / f"dt={cfg['end'].date().isoformat()}"
    try:
        target_dir.mkdir(parents=True, exist_ok=True)
        probe_fd, probe_name = tempfile.mkstemp(dir=target_dir, prefix=".write-probe.")
        os.close(probe_fd)
        os.unlink(probe_name)
    except OSError as exc:
        raise ConfigError(f"EXPORT_DIR недоступен для записи: {type(exc).__name__}: {exc}") from exc
    try:
        with psycopg.connect(connect_timeout=cfg["connect_timeout"],
                             application_name="shipments-export") as conn:
            conn.read_only = True
            found = conn.execute(
                "select count(*) from information_schema.columns "
                "where table_schema = current_schema() and table_name = %s and column_name = %s",
                (cfg["table"], cfg["column"])).fetchone()[0]
    except (psycopg.errors.UndefinedTable, psycopg.errors.UndefinedColumn,
            psycopg.errors.InsufficientPrivilege, psycopg.errors.SyntaxError) as exc:
        raise ConfigError(f"{type(exc).__name__}: {exc}") from exc
    if found == 0:
        raise ConfigError(f"в текущей схеме нет таблицы {cfg['table']} с колонкой {cfg['column']} "
                          f"(проверьте EXPORT_TABLE и EXPORT_TS_COLUMN)")


def export(cfg: dict) -> dict:
    table, column, start, end, tz = cfg["table"], cfg["column"], cfg["start"], cfg["end"], cfg["tz"]
    target_dir = cfg["export_dir"] / table / f"dt={end.date().isoformat()}"
    target = target_dir / f"{table}.csv"
    marker = target_dir / "_SUCCESS"
    log("export_started", table=table, column=column, window_start=start.isoformat(),
        window_end=end.isoformat(), target=str(target), pod=os.environ.get("HOSTNAME"))

    started = time.monotonic()
    target_dir.mkdir(parents=True, exist_ok=True)
    query = sql.SQL(
        "COPY (SELECT * FROM {table} WHERE {col} >= {start} AND {col} < {end} ORDER BY {col}) "
        "TO STDOUT WITH (FORMAT csv, HEADER)"
    ).format(table=sql.Identifier(table), col=sql.Identifier(column),
             start=sql.Literal(start), end=sql.Literal(end))

    # Своё имя временного файла у каждого запуска: ручной запуск рядом с плановым не пишет в тот же файл.
    fd, tmp_name = tempfile.mkstemp(dir=target_dir, prefix=f".{table}.", suffix=".tmp")
    os.fchmod(fd, 0o644)  # mkstemp создаёт файл 0600 — загрузчик аналитиков под другим пользователем его бы не прочитал
    tmp = Path(tmp_name)
    digest, size = hashlib.sha256(), 0
    try:
        with os.fdopen(fd, "wb") as out, \
                psycopg.connect(connect_timeout=cfg["connect_timeout"], application_name="shipments-export") as conn:
            conn.read_only = True
            conn.execute("SET TIME ZONE 'UTC'")  # время в CSV — всегда UTC со смещением
            with conn.cursor() as cur:
                with cur.copy(query) as copy:
                    for block in copy:  # поток блоками: память не зависит от числа строк
                        out.write(block)
                        digest.update(block)
                        size += len(block)
                rows = cur.rowcount
                out.flush()
                os.fsync(out.fileno())
        # Файл публикуется атомарно (os.replace), и только затем отметка перезаписывается новым
        # манифестом. Читатель не видит недописанный файл и не остаётся без отметки: до os.replace
        # лежат прошлый файл и его отметка, после — новый файл и на коротком окне прежняя отметка.
        os.replace(tmp, target)
    finally:
        tmp.unlink(missing_ok=True)

    manifest = {
        "table": table, "column": column,
        "window_start": start.isoformat(), "window_end": end.isoformat(),
        "rows": rows, "bytes": size, "sha256": digest.hexdigest(),
        "exported_at": datetime.now(tz).isoformat(timespec="seconds"),
    }
    # Своё имя временного файла отметки у каждого запуска: два запуска одного окна
    # (плановый и ручной) не пишут в один и тот же временный файл.
    marker_fd, marker_tmp_name = tempfile.mkstemp(dir=target_dir, prefix="._SUCCESS.")
    os.fchmod(marker_fd, 0o644)  # mkstemp создаёт файл 0600 — загрузчик под другим пользователем его бы не прочитал
    with os.fdopen(marker_fd, "w", encoding="utf-8") as marker_tmp:
        marker_tmp.write(json.dumps(manifest, ensure_ascii=False, indent=2))
    os.replace(marker_tmp_name, marker)
    return {**manifest, "duration_s": round(time.monotonic() - started, 2)}


def main() -> int:
    try:
        cfg = load_config()
    except ConfigError as exc:
        log("export_failed", error="ConfigError", message=str(exc), retryable=False)
        return 2
    try:
        validate(cfg)
    except ConfigError as exc:
        log("export_failed", table=cfg["table"], error="ConfigError", message=str(exc), retryable=False)
        return 2
    except Exception as exc:
        log("export_failed", table=cfg["table"], error=type(exc).__name__, message=str(exc).strip(), retryable=True)
        return 1
    try:
        result = export(cfg)
    except Exception as exc:
        log("export_failed", table=cfg["table"], error=type(exc).__name__, message=str(exc).strip(), retryable=True)
        return 1
    log("export_finished", **result,
        max_rss_mb=round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024, 1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
