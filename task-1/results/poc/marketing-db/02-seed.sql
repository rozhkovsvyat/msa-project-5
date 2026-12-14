-- Тестовые данные: 100 тыс. клиентов, 1 млн заказов за ноябрь 2026, платежи по 97 % заказов.
-- setseed делает данные одинаковыми при каждом развёртывании.

SELECT setseed(0.42);

INSERT INTO customers (customer_id, segment, email, created_at)
SELECT g,
       CASE WHEN r < 0.80 THEN 'retail' WHEN r < 0.97 THEN 'b2b' ELSE 'vip' END,
       'customer' || g || '@example.com',
       TIMESTAMPTZ '2024-01-01' + random() * INTERVAL '700 days'
FROM (SELECT g, random() AS r FROM generate_series(1, 100000) AS g) AS t;

INSERT INTO orders (order_id, customer_id, amount, created_at)
SELECT g,
       1 + floor(random() * 100000)::bigint,
       round((500 + random() * 9500)::numeric, 2),
       TIMESTAMPTZ '2026-11-01' + random() * INTERVAL '30 days'
FROM generate_series(1, 1000000) AS g;

INSERT INTO payments (payment_id, order_id, amount, paid_at)
SELECT o.order_id, o.order_id, o.amount, o.created_at + INTERVAL '5 minutes'
FROM orders AS o
WHERE random() < 0.97;

ANALYZE;
