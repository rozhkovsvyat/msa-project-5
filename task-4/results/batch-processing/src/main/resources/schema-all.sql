-- Результирующая таблица: ключ — productId (в шаблоне было два PRIMARY KEY, такой скрипт не выполняется).
CREATE TABLE products  (
    productId BIGINT NOT NULL PRIMARY KEY,
    productSku BIGINT NOT NULL,
    productName VARCHAR(20),
    productAmount BIGINT,
    productData VARCHAR(120)
);

-- Справочник программы лояльности по артикулу.
CREATE TABLE loyality_data  (
    productSku BIGINT NOT NULL PRIMARY KEY,
    loyalityData VARCHAR(120)
);

-- Строки отчёта, которые не прошли проверку: что и где исправить в файле.
CREATE TABLE products_rejected (
    id BIGSERIAL PRIMARY KEY,
    inputFile VARCHAR(500) NOT NULL,
    lineNumber INT,
    rawLine TEXT,
    reason VARCHAR(500) NOT NULL,
    rejectedAt TIMESTAMPTZ NOT NULL DEFAULT now()
);
