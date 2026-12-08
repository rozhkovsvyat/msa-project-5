-- Остатки товаров по складам. Ключ — склад и productId: отчёты разных складов об одном товаре не затирают друг друга.
-- reportDate и shift — из какого отчёта строка: более старый отчёт её не перезапишет.
-- В шаблоне было два PRIMARY KEY, такой скрипт не выполнялся.
CREATE TABLE products  (
    warehouse VARCHAR(40) NOT NULL,
    productId BIGINT NOT NULL,
    productSku BIGINT NOT NULL,
    productName VARCHAR(20),
    productAmount BIGINT,
    productData VARCHAR(120),
    reportDate DATE NOT NULL,
    shift SMALLINT NOT NULL,
    updatedAt TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (warehouse, productId)
);

-- Промежуточная таблица: строки одной версии файла до применения к остаткам. jobInstanceId — экземпляр задания,
-- то есть путь и версия файла. Шаг загрузки пишет сюда чанками и после сбоя продолжает с последнего коммита.
-- Шаг применения переносит строки в products одной транзакцией и в ней же удаляет их отсюда.
-- Таблица обычная, не UNLOGGED: после аварийного перезапуска PostgreSQL очищает UNLOGGED-таблицы,
-- а позиция чтения в JobRepository осталась бы, и продолжение применило бы файл без начала.
CREATE TABLE products_staging  (
    jobInstanceId BIGINT NOT NULL,
    productId BIGINT NOT NULL,
    productSku BIGINT NOT NULL,
    productName VARCHAR(20),
    productAmount BIGINT,
    productData VARCHAR(120),
    PRIMARY KEY (jobInstanceId, productId)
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
