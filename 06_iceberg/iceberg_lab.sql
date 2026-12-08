-- Sustituye <ACCOUNT_ID> por el ID de tu cuenta (aws sts get-caller-identity --query Account).
-- =====================================================================
--  Paso 6 - Apache Iceberg vs Parquet "a secas" (Athena, workgroup dea-lab)
--  Ejecuta los bloques EN ORDEN, uno a uno, en la consola de Athena.
--  Coste: ~0 (Athena factura un minimo de 10 MB por consulta; los datos ocupan KB)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0) El problema: Parquet "a secas" NO admite UPDATE/DELETE/MERGE
--    Esta consulta FALLA a proposito (tabla Hive/Parquet normal).
-- ---------------------------------------------------------------------
UPDATE dea_lab.processed_ventas SET precio = 0 WHERE producto = 'Portatil';
-- -> Error: solo las tablas Iceberg admiten UPDATE.
--    Con Parquet, para corregir 1 fila hay que REESCRIBIR la particion entera
--    (es lo que hace tu Glue Job con purge_s3_path + escritura completa).


-- ---------------------------------------------------------------------
-- 1) Crear tabla Iceberg con PARTICIONADO OCULTO (hidden partitioning)
--    Se particiona por month(fecha): NO hacen falta columnas anio/mes.
--    El usuario filtra por fecha y Iceberg poda solo.
-- ---------------------------------------------------------------------
CREATE TABLE dea_lab.ventas_iceberg (
    fecha     date,
    producto  string,
    categoria string,
    cantidad  int,
    precio    double,
    ciudad    string,
    importe   double
)
PARTITIONED BY (month(fecha))
LOCATION 's3://dea-lab-<ACCOUNT_ID>-eun1/iceberg/ventas/'
TBLPROPERTIES ('table_type' = 'ICEBERG', 'format' = 'parquet', 'write_compression' = 'snappy');


-- 2) Carga inicial desde la tabla processed (snapshot 1)
INSERT INTO dea_lab.ventas_iceberg
SELECT fecha, producto, categoria, cantidad, precio, ciudad, importe
FROM dea_lab.processed_ventas;


-- 3) Metadatos: cada escritura es un SNAPSHOT. Apunta el snapshot_id de esta fila.
SELECT committed_at, snapshot_id, operation, summary
FROM "dea_lab"."ventas_iceberg$snapshots"
ORDER BY committed_at;


-- ---------------------------------------------------------------------
-- 4) ACID: UPDATE y DELETE a nivel de fila (snapshots 2 y 3)
-- ---------------------------------------------------------------------
-- Correccion de negocio: los portatiles de junio 2026 tenian un 10% de descuento
UPDATE dea_lab.ventas_iceberg
SET precio  = ROUND(precio * 0.9, 2),
    importe = ROUND(importe * 0.9, 2)
WHERE producto = 'Portatil' AND fecha >= DATE '2026-06-01';

-- "Derecho al olvido" (RGPD): borrar ventas concretas
DELETE FROM dea_lab.ventas_iceberg
WHERE ciudad = 'Bilbao' AND fecha < DATE '2025-02-01';


-- ---------------------------------------------------------------------
-- 5) MERGE (upsert): actualizar si existe, insertar si no (snapshot 4)
--    Patron tipico de CDC (cambios que llegan de una BD operacional)
-- ---------------------------------------------------------------------
MERGE INTO dea_lab.ventas_iceberg t
USING (
    SELECT fecha, producto, categoria,
           CAST(cantidad AS int)    AS cantidad,
           CAST(precio   AS double) AS precio,
           ciudad,
           CAST(importe  AS double) AS importe
    FROM (VALUES
        (DATE '2026-06-30', 'Portatil',  'Electronica', 2, 899.00, 'Madrid',  1798.00),  -- puede existir -> UPDATE
        (DATE '2026-07-01', 'Bicicleta', 'Deportes',    1, 459.00, 'Sevilla',  459.00)   -- julio no existe -> INSERT
    ) AS v(fecha, producto, categoria, cantidad, precio, ciudad, importe)
) s
ON  t.fecha = s.fecha AND t.producto = s.producto AND t.ciudad = s.ciudad
WHEN MATCHED THEN
    UPDATE SET cantidad = s.cantidad, precio = s.precio, importe = s.importe
WHEN NOT MATCHED THEN
    INSERT (fecha, producto, categoria, cantidad, precio, ciudad, importe)
    VALUES (s.fecha, s.producto, s.categoria, s.cantidad, s.precio, s.ciudad, s.importe);


-- ---------------------------------------------------------------------
-- 6) TIME TRAVEL: la tabla "como estaba" antes de los cambios
-- ---------------------------------------------------------------------
-- Estado actual
SELECT COUNT(*) AS filas, ROUND(SUM(importe), 2) AS importe FROM dea_lab.ventas_iceberg;

-- Estado en el snapshot 1 (pega aqui el snapshot_id del paso 3)
SELECT COUNT(*) AS filas, ROUND(SUM(importe), 2) AS importe
FROM dea_lab.ventas_iceberg FOR VERSION AS OF 1234567890123456789;

-- O por fecha/hora (ajusta los minutos a cuando hiciste el INSERT)
SELECT COUNT(*) AS filas, ROUND(SUM(importe), 2) AS importe
FROM dea_lab.ventas_iceberg FOR TIMESTAMP AS OF (current_timestamp - interval '10' minute);

-- Historial completo de operaciones
SELECT committed_at, snapshot_id, operation FROM "dea_lab"."ventas_iceberg$snapshots" ORDER BY committed_at;


-- ---------------------------------------------------------------------
-- 7) SCHEMA EVOLUTION: anadir columna sin reescribir ningun fichero
-- ---------------------------------------------------------------------
ALTER TABLE dea_lab.ventas_iceberg ADD COLUMNS (canal string);

SELECT fecha, producto, canal FROM dea_lab.ventas_iceberg LIMIT 5;   -- canal = NULL en filas antiguas

UPDATE dea_lab.ventas_iceberg SET canal = 'online' WHERE fecha >= DATE '2026-06-01';


-- ---------------------------------------------------------------------
-- 8) MANTENIMIENTO: cada escritura genera ficheros nuevos -> ficheros pequenos
-- ---------------------------------------------------------------------
-- Cuantos ficheros de datos hay ahora
SELECT COUNT(*) AS ficheros, SUM(file_size_in_bytes) AS bytes FROM "dea_lab"."ventas_iceberg$files";

-- Compactacion: junta ficheros pequenos (y aplica los borrados pendientes)
OPTIMIZE dea_lab.ventas_iceberg REWRITE DATA USING BIN_PACK;

-- Vuelve a contar ficheros (deberian ser menos)
SELECT COUNT(*) AS ficheros, SUM(file_size_in_bytes) AS bytes FROM "dea_lab"."ventas_iceberg$files";

-- Expira snapshots antiguos y borra ficheros huerfanos (limita el time travel)
-- Por defecto solo expira snapshots de mas de 5 dias (vacuum_max_snapshot_age_seconds = 432000)
VACUUM dea_lab.ventas_iceberg;
