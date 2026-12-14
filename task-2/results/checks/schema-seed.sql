-- Синтетическая БД для проверки запроса прайс-листа: верхние границы объёмов из задания.
-- 10 000 товаров (из них 9 800 активных), 200 категорий, 500 клиентов, 20 000 цен клиентов.
CREATE TABLE categories (id int PRIMARY KEY, name text NOT NULL);
CREATE TABLE products (
    id int PRIMARY KEY, sku text NOT NULL UNIQUE, name text NOT NULL,
    category_id int NOT NULL REFERENCES categories (id),
    base_price numeric(12, 2) NOT NULL, is_active boolean NOT NULL DEFAULT true);
CREATE TABLE clients (
    id int PRIMARY KEY, name text NOT NULL,
    price_list_format text NOT NULL DEFAULT 'csv' CHECK (price_list_format IN ('csv', 'xlsx')));
CREATE TABLE client_prices (
    client_id int NOT NULL REFERENCES clients (id), product_id int NOT NULL REFERENCES products (id),
    price numeric(12, 2) NOT NULL, PRIMARY KEY (client_id, product_id));

SELECT setseed(0.2);
INSERT INTO categories SELECT g, 'Категория ' || g FROM generate_series(1, 200) g;
INSERT INTO products SELECT g, 'SKU-' || lpad(g::text, 6, '0'), 'Товар ' || g, 1 + g % 200,
       round((100 + random() * 99900)::numeric, 2), g % 50 <> 0 FROM generate_series(1, 10000) g;
INSERT INTO clients SELECT g, 'ООО «Клиент ' || g || '»', CASE WHEN g % 5 = 0 THEN 'xlsx' ELSE 'csv' END
FROM generate_series(1, 500) g;
-- 21 000 случайных пар клиент–товар, повторы убираются, остаётся ровно 20 000
INSERT INTO client_prices
SELECT c, p, round((100 + random() * 99900)::numeric, 2)
FROM (SELECT DISTINCT c, p
      FROM (SELECT 1 + floor(random() * 500)::int AS c, 1 + floor(random() * 10000)::int AS p
            FROM generate_series(1, 21000)) s) d
LIMIT 20000;
ANALYZE;
