-- Схема БД аналитиков по перевозкам (пять таблиц из условия задания).
CREATE TABLE clients (
    id          bigint PRIMARY KEY,
    name        text        NOT NULL,
    inn         varchar(12) NOT NULL,
    city        text        NOT NULL,
    created_at  timestamptz NOT NULL
);

CREATE TABLE drivers (
    id          bigint PRIMARY KEY,
    full_name   text NOT NULL,
    license_no  text NOT NULL,
    phone       text,
    hired_at    date NOT NULL
);

CREATE TABLE vehicles (
    id           bigint PRIMARY KEY,
    plate_no     text NOT NULL,
    model        text NOT NULL,
    capacity_kg  integer NOT NULL
);

CREATE TABLE shipments (
    id                bigint PRIMARY KEY,
    client_id         bigint NOT NULL REFERENCES clients (id),
    driver_id         bigint REFERENCES drivers (id),
    vehicle_id        bigint REFERENCES vehicles (id),
    origin_city       text NOT NULL,
    destination_city  text NOT NULL,
    weight_kg         numeric(10, 2) NOT NULL,
    price_rub         numeric(12, 2) NOT NULL,
    status            text NOT NULL CHECK (status IN ('created', 'assigned', 'in_transit', 'delivered', 'cancelled')),
    created_at        timestamptz NOT NULL,
    updated_at        timestamptz NOT NULL
);
-- Выгрузка выбирает строки по окну updated_at: без индекса это полный проход таблицы.
CREATE INDEX shipments_updated_at_idx ON shipments (updated_at);

CREATE TABLE shipment_events (
    id           bigint PRIMARY KEY,
    shipment_id  bigint NOT NULL REFERENCES shipments (id),
    event_type   text NOT NULL,
    event_at     timestamptz NOT NULL,
    location     text NOT NULL
);
