-- Данные стенда: объёмы из условия задания, перевозки за последние трое суток от момента заливки.
SELECT setseed(0.42);

INSERT INTO clients (id, name, inn, city, created_at)
SELECT g,
       'ООО «Заказчик ' || g || '»',
       (7700000000 + g)::text,
       (ARRAY['Москва', 'Казань', 'Самара', 'Тверь', 'Владимир', 'Ярославль', 'Рязань', 'Тула'])[1 + g % 8],
       now() - (g % 900) * interval '1 day'
FROM generate_series(1, 20000) AS g;

INSERT INTO drivers (id, full_name, license_no, phone, hired_at)
SELECT g,
       'Водитель ' || g,
       lpad(g::text, 10, '0'),
       '+7900' || lpad(g::text, 7, '0'),
       current_date - (g % 2000)
FROM generate_series(1, 3000) AS g;

INSERT INTO vehicles (id, plate_no, model, capacity_kg)
SELECT g,
       'А' || lpad(g::text, 3, '0') || 'ВС77',
       (ARRAY['ГАЗель Next', 'КАМАЗ 65115', 'Volvo FH', 'MAN TGX'])[1 + g % 4],
       (ARRAY[1500, 10000, 20000, 20000])[1 + g % 4]
FROM generate_series(1, 1500) AS g;

INSERT INTO shipments (id, client_id, driver_id, vehicle_id, origin_city, destination_city,
                       weight_kg, price_rub, status, created_at, updated_at)
SELECT g,
       1 + floor(random() * 20000)::int,
       1 + floor(random() * 3000)::int,
       1 + floor(random() * 1500)::int,
       (ARRAY['Москва', 'Казань', 'Самара', 'Тверь', 'Владимир', 'Ярославль', 'Рязань', 'Тула'])[1 + floor(random() * 8)::int],
       (ARRAY['Москва', 'Казань', 'Самара', 'Тверь', 'Владимир', 'Ярославль', 'Рязань', 'Тула'])[1 + floor(random() * 8)::int],
       round((50 + random() * 19950)::numeric, 2),
       round((1500 + random() * 148500)::numeric, 2),
       (ARRAY['created', 'assigned', 'in_transit', 'delivered', 'cancelled'])[1 + floor(random() * 5)::int],
       created_at,
       least(now(), created_at + random() * interval '30 hours')
FROM (SELECT g, now() - random() * interval '72 hours' AS created_at
      FROM generate_series(1, 360000) AS g) AS s;

-- В среднем 2,5 события на перевозку — около 900 тыс. строк.
INSERT INTO shipment_events (id, shipment_id, event_type, event_at, location)
SELECT row_number() OVER (ORDER BY s.id, n),
       s.id,
       (ARRAY['created', 'assigned', 'picked_up', 'in_transit'])[n],
       s.created_at + (n - 1) * (s.updated_at - s.created_at) / 4,
       s.origin_city
FROM shipments AS s
CROSS JOIN LATERAL generate_series(1, 1 + (s.id % 4)::int) AS n;

ANALYZE;
