-- Источник маркетингового отчёта: клиенты, заказы и платежи (PostgreSQL),
-- промежуточная таблица для статусов доставок из CSV и итоговые витрины.

CREATE TABLE customers (
    customer_id bigint PRIMARY KEY,
    segment     text        NOT NULL CHECK (segment IN ('retail', 'b2b', 'vip')),
    email       text        NOT NULL,
    created_at  timestamptz NOT NULL
);

CREATE TABLE orders (
    order_id    bigint PRIMARY KEY,
    customer_id bigint        NOT NULL REFERENCES customers,
    amount      numeric(12,2) NOT NULL,
    created_at  timestamptz   NOT NULL
);
CREATE INDEX orders_customer_idx ON orders (customer_id);

CREATE TABLE payments (
    payment_id bigint PRIMARY KEY,
    order_id   bigint        NOT NULL UNIQUE REFERENCES orders,
    amount     numeric(12,2) NOT NULL,
    paid_at    timestamptz   NOT NULL
);

-- Промежуточная таблица статусов доставок из файла за день; перезаливается целиком
-- за дату (повторный запуск идемпотентен).
CREATE TABLE stg_delivery_status (
    report_date date        NOT NULL,
    order_id    bigint      NOT NULL,
    status      text        NOT NULL,
    updated_at  timestamptz NOT NULL,
    PRIMARY KEY (report_date, order_id)
);

CREATE TABLE customer_delivery_report (
    report_date   date          NOT NULL,
    customer_id   bigint        NOT NULL,
    segment       text          NOT NULL,
    orders        integer       NOT NULL,
    paid_amount   numeric(14,2) NOT NULL,
    unpaid_orders integer       NOT NULL,
    delivered     integer       NOT NULL,
    in_transit    integer       NOT NULL,
    failed        integer       NOT NULL,
    PRIMARY KEY (report_date, customer_id)
);

CREATE TABLE delivery_incidents (
    report_date   date          NOT NULL,
    customer_id   bigint        NOT NULL,
    segment       text          NOT NULL,
    failed_orders integer       NOT NULL,
    paid_amount   numeric(14,2) NOT NULL,
    PRIMARY KEY (report_date, customer_id)
);
