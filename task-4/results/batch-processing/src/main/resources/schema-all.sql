-- Результирующая таблица. Ключ — productId: в шаблоне было два PRIMARY KEY, такой скрипт не выполняется.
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

-- Отклонённые строки отчёта: что и где исправить в файле.
-- Одна строка таблицы на строку версии файла; jobExecutionId — запуск, который нашёл ошибку последним.
CREATE TABLE products_rejected (
    id BIGSERIAL PRIMARY KEY,
    inputFile VARCHAR(500) NOT NULL,
    fileVersion VARCHAR(100) NOT NULL,
    lineNumber INT NOT NULL,
    rawLine TEXT,
    reason VARCHAR(500) NOT NULL,
    jobExecutionId BIGINT NOT NULL,
    rejectedAt TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (inputFile, fileVersion, lineNumber)
);
