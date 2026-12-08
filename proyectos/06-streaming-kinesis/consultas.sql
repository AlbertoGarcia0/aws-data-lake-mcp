-- Proyecto 06 - Consultas en Athena sobre la tabla Iceberg que escribe Firehose
-- Base de datos: dea_lab_06_db  ·  Workgroup con resultados en S3 (ver proyecto 01)

-- 1. ¿Llegan datos? Registros por minuto (la latencia es el buffer de Firehose, 60 s por defecto)
SELECT date_trunc('minute', from_iso8601_timestamp(ts)) AS minuto, count(*) AS pagos, round(sum(importe), 2) AS total
FROM dea_lab_06_db.pagos
GROUP BY 1 ORDER BY 1 DESC LIMIT 15;

-- 2. Deduplicación: con unique_keys = ["pago_id"], cada pago aparece UNA vez aunque el productor lo reenvíe
SELECT count(*) AS filas, count(DISTINCT pago_id) AS pagos_unicos
FROM dea_lab_06_db.pagos;

-- 3. Clientes con más importe sospechoso (mismo umbral que la Lambda)
SELECT cliente_id, count(*) AS pagos_altos, round(sum(importe), 2) AS importe
FROM dea_lab_06_db.pagos
WHERE importe > 500
GROUP BY cliente_id ORDER BY importe DESC LIMIT 10;

-- 4. Cada commit de Firehose es un snapshot de Iceberg: se ve el ritmo de escritura
SELECT committed_at, operation, summary['added-records'] AS anadidos, summary['added-data-files'] AS ficheros
FROM "dea_lab_06_db"."pagos$snapshots"
ORDER BY committed_at DESC LIMIT 10;

-- 5. Ficheros pequeños: con buffer de 60 s salen muchos ficheros de pocos KB
SELECT count(*) AS ficheros, round(avg(file_size_in_bytes) / 1024.0, 1) AS kb_medio
FROM "dea_lab_06_db"."pagos$files";

-- 6. Compactación (Athena) o, mejor, la optimización automática de tablas del Glue Data Catalog
OPTIMIZE dea_lab_06_db.pagos REWRITE DATA USING BIN_PACK;
