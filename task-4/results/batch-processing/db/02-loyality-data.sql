-- Справочник лояльности из loyality_data.csv шаблона. Выполняется один раз, при создании пустой базы.
COPY loyality_data (productSku, loyalityData) FROM '/seed/loyality_data.csv' WITH (FORMAT csv);
