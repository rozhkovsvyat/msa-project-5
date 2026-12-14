"""Отчёт маркетинга по клиентам за день.

Источники: CSV-файл статусов доставок за день (файловое хранилище) и таблицы PostgreSQL
с заказами, платежами и клиентами. Итог — витрина customer_delivery_report и CSV-выгрузка.

Запуск — по событию «файл статусов за день загружен» (Asset delivery_statuses, дата в extra
события) или вручную с параметром report_date. Объём за запуск — около 1 млн строк статусов
и 1 млн заказов: строки не проходят через Airflow (XCom), их грузит и считает PostgreSQL,
Airflow управляет порядком шагов, ветвлением, повторами и оповещениями.
"""

from __future__ import annotations

import csv
import os
from datetime import date, timedelta
from pathlib import Path

import psycopg
from airflow.providers.postgres.hooks.postgres import PostgresHook
from airflow.providers.smtp.notifications.smtp import SmtpNotifier
from airflow.sdk import Asset, Param, TriggerRule, dag, task
from airflow.sdk.exceptions import AirflowFailException

DATA = Path("/opt/airflow/data")
DB = "marketing_db"
HEADER = ["order_id", "status", "updated_at"]
STATUSES = ["delivered", "in_transit", "failed"]
COPY_CHUNK = 1 << 20  # файл идёт в COPY кусками по 1 МБ, целиком в память не читается
MAIL_TO = "marketing-reports@example.com"
UI = os.environ.get("AIRFLOW__API__BASE_URL", "http://localhost:8080")

DELIVERY_STATUSES = Asset(name="delivery_statuses", uri="file:///opt/airflow/data/incoming/")

RUN_LINK = UI + "/dags/{{ dag.dag_id }}/runs/{{ dag_run.run_id | urlencode }}"

# Письма на уровне DAG. Контекст шаблона — последний завершившийся шаг запуска (ti):
# при успехе это export_report, при сбое — упавший шаг.
notify_success = SmtpNotifier(
    to=MAIL_TO,
    subject="[Airflow] {{ dag.dag_id }}: отчёт за {{ ti.xcom_pull(task_ids='resolve_source')['report_date'] }} готов",
    html_content=(
        "{% set m = ti.xcom_pull(task_ids='build_customer_report') %}"
        "{% set incidents = ti.xcom_pull(task_ids='register_delivery_incidents') %}"
        "<p>Пайплайн <b>{{ dag.dag_id }}</b> завершён успешно.</p>"
        "<p>Клиентов в отчёте: {{ m['customers'] }}, заказов: {{ m['orders'] }}, "
        "недоставлено: {{ m['failed'] }} ({{ '%.2f' | format(m['failed_share'] * 100) }} %).</p>"
        "<p>Статусов из файла, которым не нашлось заказа в orders: "
        "{{ m['statuses_without_order'] }} — мера расхождения двух источников.</p>"
        "{% if incidents is not none %}<p><b>Доля недоставленных выше порога</b> — "
        "в delivery_incidents {{ incidents }} клиентов с двумя и более недоставленными заказами.</p>"
        "{% else %}<p>Доля недоставленных в пределах порога, инциденты не заводились.</p>{% endif %}"
        "<p>Выгрузка: {{ ti.xcom_pull(task_ids='export_report')['path'] }}</p>"
        f'<p>Запуск: <a href="{RUN_LINK}">{{{{ dag_run.run_id }}}}</a></p>'
    ),
)

notify_failure = SmtpNotifier(
    to=MAIL_TO,
    subject="[Airflow] {{ dag.dag_id }}: СБОЙ на шаге {{ ti.task_id }}",
    html_content=(
        "<p>Пайплайн <b>{{ dag.dag_id }}</b> завершился с ошибкой, отчёт не сформирован.</p>"
        "<p>Упал шаг <b>{{ ti.task_id }}</b>, попытка {{ ti.try_number }}.</p>"
        f'<p>Запуск: <a href="{RUN_LINK}">{{{{ dag_run.run_id }}}}</a> — лог шага с текстом ошибки.</p>'
    ),
)

# Повторы для временных сбоев (источник недоступен, обрыв соединения):
# 3 повтора, пауза 20 с, каждая следующая вдвое длиннее, не больше 5 мин.
# Ошибки данных (битый файл) повтором не лечатся — шаг бросает AirflowFailException
# и падает сразу, без повторов.
DEFAULT_ARGS = {
    "retries": 3,
    "retry_delay": timedelta(seconds=20),
    "retry_exponential_backoff": 2.0,
    "max_retry_delay": timedelta(minutes=5),
    "execution_timeout": timedelta(minutes=30),
}


def _connect() -> psycopg.Connection:
    """Соединение с базой-источником; транзакции — явные блоки conn.transaction()."""
    conn = PostgresHook(postgres_conn_id=DB).get_conn()
    conn.autocommit = True
    return conn


@dag(
    dag_id="marketing_customer_report",
    schedule=[DELIVERY_STATUSES],
    catchup=False,
    max_active_runs=1,
    default_args=DEFAULT_ARGS,
    params={
        "report_date": Param(None, type=["null", "string"], format="date",
                             description="Дата отчёта для ручного запуска; при запуске по событию берётся из события"),
        "failed_share_threshold": Param(0.05, type="number", minimum=0, maximum=1,
                                        description="Доля недоставленных заказов, выше которой заводятся инциденты"),
    },
    on_success_callback=notify_success,
    on_failure_callback=notify_failure,
    tags=["marketing", "poc"],
    doc_md=__doc__,
)
def marketing_customer_report():
    @task
    def resolve_source(**context) -> dict:
        """Дата отчёта и путь к файлу статусов. Нет файла или даты — ошибка данных, повтор не поможет."""
        report_date = context["params"].get("report_date")
        event_dates = {
            (event.extra or {}).get("report_date")
            for events in (context.get("triggering_asset_events") or {}).values()
            for event in events
            if (event.extra or {}).get("report_date")
        }
        # Два события с разными датами в одном запуске: молча взять последнюю — потерять отчёт
        # за другую дату. Такой запуск лечится не повтором, а разделением событий.
        if len(event_dates) > 1:
            raise AirflowFailException(
                f"в один запуск попали события с разными датами отчёта {sorted(event_dates)}: "
                "нужно по одному событию на дату"
            )
        if event_dates:
            report_date = event_dates.pop()
        if not report_date:
            raise AirflowFailException("не задана дата отчёта: ни в событии, ни в параметре report_date")
        try:
            report_date = date.fromisoformat(report_date).isoformat()
        except (TypeError, ValueError) as e:
            raise AirflowFailException(f"дата отчёта {report_date!r} не в формате ГГГГ-ММ-ДД") from e
        path = DATA / "incoming" / f"deliveries_{report_date}.csv"
        if not path.is_file():
            raise AirflowFailException(f"нет файла статусов доставок {path}")
        return {"report_date": report_date, "path": str(path)}

    @task
    def load_delivery_statuses(source: dict) -> dict:
        """Файл → промежуточная таблица одной транзакцией: COPY потоком, проверки, замена за дату."""
        path = Path(source["path"])
        d = date.fromisoformat(source["report_date"])
        with path.open(encoding="utf-8", newline="") as f:
            header = next(csv.reader(f), None)
        if header != HEADER:
            raise AirflowFailException(f"{path.name}: заголовок {header}, ожидается {HEADER}")

        with _connect() as conn, conn.transaction(), conn.cursor() as cur:
            cur.execute(
                "CREATE TEMP TABLE incoming (order_id bigint, status text, updated_at timestamptz) ON COMMIT DROP"
            )
            try:
                with path.open("rb") as f, cur.copy("COPY incoming FROM STDIN WITH (FORMAT csv, HEADER true)") as copy:
                    while chunk := f.read(COPY_CHUNK):
                        copy.write(chunk)
            except psycopg.DataError as e:
                raise AirflowFailException(f"{path.name}: файл повреждён — {e}") from e
            # Пустые order_id или status дали бы NOT NULL-ошибку на вставке в промежуточную
            # таблицу. Это ошибка данных, а не сбой соединения: ловим здесь — повтор не поможет.
            cur.execute("SELECT count(*) FROM incoming WHERE order_id IS NULL OR status IS NULL")
            (incomplete,) = cur.fetchone()
            if incomplete:
                raise AirflowFailException(f"{path.name}: {incomplete} строк без order_id или status")
            cur.execute(
                "SELECT status, count(*) FROM incoming WHERE status <> ALL(%s) GROUP BY status ORDER BY 2 DESC LIMIT 5",
                (STATUSES,),
            )
            unknown = cur.fetchall()
            if unknown:
                raise AirflowFailException(f"{path.name}: неизвестные статусы доставки {unknown}")
            cur.execute("SELECT count(*), count(*) - count(DISTINCT order_id) FROM incoming")
            rows, duplicates = cur.fetchone()
            if duplicates:
                raise AirflowFailException(f"{path.name}: {duplicates} повторов order_id")
            cur.execute("DELETE FROM stg_delivery_status WHERE report_date = %s", (d,))
            cur.execute(
                "INSERT INTO stg_delivery_status (report_date, order_id, status, updated_at) "
                "SELECT %s, order_id, status, updated_at FROM incoming",
                (d,),
            )
        print(f"{path.name}: загружено {rows} строк")
        return {"rows": rows}

    @task
    def build_customer_report(source: dict, loaded: dict) -> dict:
        """Статусы + заказы + платежи + клиенты → витрина по клиентам за дату. Считает PostgreSQL."""
        d = date.fromisoformat(source["report_date"])
        with _connect() as conn, conn.transaction(), conn.cursor() as cur:
            cur.execute("DELETE FROM customer_delivery_report WHERE report_date = %s", (d,))
            cur.execute(
                """
                INSERT INTO customer_delivery_report
                    (report_date, customer_id, segment, orders, paid_amount, unpaid_orders, delivered, in_transit, failed)
                SELECT s.report_date, c.customer_id, c.segment,
                       count(*),
                       coalesce(sum(p.amount), 0),
                       count(*) FILTER (WHERE p.order_id IS NULL),
                       count(*) FILTER (WHERE s.status = 'delivered'),
                       count(*) FILTER (WHERE s.status = 'in_transit'),
                       count(*) FILTER (WHERE s.status = 'failed')
                FROM stg_delivery_status s
                JOIN orders o ON o.order_id = s.order_id
                JOIN customers c ON c.customer_id = o.customer_id
                LEFT JOIN payments p ON p.order_id = o.order_id
                WHERE s.report_date = %s
                GROUP BY s.report_date, c.customer_id, c.segment
                """,
                (d,),
            )
            cur.execute(
                "SELECT count(*), coalesce(sum(orders), 0), coalesce(sum(failed), 0) "
                "FROM customer_delivery_report WHERE report_date = %s",
                (d,),
            )
            customers, orders, failed = cur.fetchone()
        metrics = {
            "customers": customers,
            "orders": int(orders),
            "failed": int(failed),
            "failed_share": round(failed / orders, 4) if orders else 0.0,
            # Сколько статусов из файла не нашлось в заказах — мера расхождения двух источников.
            "statuses_without_order": loaded["rows"] - int(orders),
        }
        print(
            f"клиентов {metrics['customers']}, заказов {metrics['orders']}, "
            f"недоставлено {metrics['failed']} ({metrics['failed_share']:.2%}), "
            f"статусов без заказа в orders: {metrics['statuses_without_order']}"
        )
        return metrics

    @task.branch
    def check_delivery_failures(metrics: dict, **context) -> str:
        """Ветвление: доля недоставленных выше порога — заводим инциденты, иначе обычный отчёт."""
        threshold = context["params"]["failed_share_threshold"]
        print(f"доля недоставленных {metrics['failed_share']:.2%}, порог {threshold:.2%}")
        return "register_delivery_incidents" if metrics["failed_share"] > threshold else "no_incidents"

    @task
    def register_delivery_incidents(source: dict) -> int:
        """Клиенты с двумя и более недоставленными заказами — список для маркетинга (компенсации, звонки)."""
        d = date.fromisoformat(source["report_date"])
        with _connect() as conn, conn.transaction(), conn.cursor() as cur:
            cur.execute("DELETE FROM delivery_incidents WHERE report_date = %s", (d,))
            cur.execute(
                "INSERT INTO delivery_incidents (report_date, customer_id, segment, failed_orders, paid_amount) "
                "SELECT report_date, customer_id, segment, failed, paid_amount FROM customer_delivery_report "
                "WHERE report_date = %s AND failed >= 2",
                (d,),
            )
            return cur.rowcount

    @task(task_id="no_incidents")
    def clear_delivery_incidents(source: dict) -> int:
        """Ветка без инцидентов: стираем инциденты за дату, если прошлый запуск за неё их завёл."""
        d = date.fromisoformat(source["report_date"])
        with _connect() as conn, conn.transaction(), conn.cursor() as cur:
            cur.execute("DELETE FROM delivery_incidents WHERE report_date = %s", (d,))
            removed = cur.rowcount
        if removed:
            print(f"удалено {removed} инцидентов за {d}: доля недоставленных в пределах порога")
        return removed

    @task(trigger_rule=TriggerRule.NONE_FAILED_MIN_ONE_SUCCESS)
    def export_report(source: dict) -> dict:
        """Витрина за дату → CSV для маркетинга. Пишем во временный файл и переименовываем, чтобы не было половинок."""
        d = date.fromisoformat(source["report_date"])
        out = DATA / "reports" / f"customer_report_{d}.csv"
        out.parent.mkdir(parents=True, exist_ok=True)
        tmp = out.with_suffix(".csv.part")
        query = (
            "COPY (SELECT customer_id, segment, orders, paid_amount, unpaid_orders, delivered, in_transit, failed "
            "FROM customer_delivery_report WHERE report_date = %s ORDER BY customer_id) "
            "TO STDOUT WITH (FORMAT csv, HEADER true)"
        )
        with _connect() as conn, conn.cursor() as cur, tmp.open("wb") as f, cur.copy(query, (d,)) as copy:
            for data in copy:
                f.write(data)
        tmp.replace(out)
        return {"path": str(out), "bytes": out.stat().st_size}

    source = resolve_source()
    loaded = load_delivery_statuses(source)
    metrics = build_customer_report(source, loaded)
    branch = check_delivery_failures(metrics)
    incidents = register_delivery_incidents(source)
    no_incidents = clear_delivery_incidents(source)
    branch >> [incidents, no_incidents]
    [incidents, no_incidents] >> export_report(source)


marketing_customer_report()
