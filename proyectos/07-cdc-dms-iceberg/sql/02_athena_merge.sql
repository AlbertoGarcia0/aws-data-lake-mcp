-- Proyecto 07 - Paso 2: de los ficheros CDC de DMS a una tabla Iceberg con el estado actual
-- Workgroup: dea-lab-07  ·  Base de datos: dea_lab_07_db  ·  Sustituye <BUCKET> por la salida "bucket"

-- 1. Tabla externa sobre lo que escribe DMS: raw/public/clientes/
--    LOAD*.parquet = carga inicial ; <fecha>.parquet = cambios CDC
--    Columnas extra de DMS: Op ('I','U','D') y ts_cambio (commit en el origen)
CREATE EXTERNAL TABLE IF NOT EXISTS dea_lab_07_db.cdc_clientes (
    op          string,
    ts_cambio   string,
    cliente_id  int,
    nombre      string,
    email       string,
    ciudad      string,
    actualizado timestamp
)
STORED AS PARQUET
LOCATION 's3://<BUCKET>/raw/public/clientes/';

-- Comprueba qué ha llegado: 1000 'I' de la carga inicial + 1 'I' + 51 'U' + 10 'D' del CDC
SELECT op, count(*) FROM dea_lab_07_db.cdc_clientes GROUP BY op;

-- 2. Tabla Iceberg con el estado actual (zona processed)
CREATE TABLE IF NOT EXISTS dea_lab_07_db.clientes (
    cliente_id  int,
    nombre      string,
    email       string,
    ciudad      string,
    actualizado timestamp,
    ts_cambio   string
)
LOCATION 's3://<BUCKET>/iceberg/clientes/'
TBLPROPERTIES ('table_type' = 'ICEBERG', 'format' = 'parquet');

-- 3. MERGE incremental. Claves del patrón:
--    a) Quedarse SOLO con el último cambio de cada clave (ROW_NUMBER por ts_cambio):
--       el cliente 1 tiene dos UPDATE y solo vale el último.
--    b) Procesar solo lo nuevo (ts_cambio > máximo ya aplicado): el MERGE es idempotente
--       y se puede relanzar sin duplicar.
--    c) Una fila que se inserta y se borra en el mismo lote no debe llegar a la tabla.
MERGE INTO dea_lab_07_db.clientes AS t
USING (
    SELECT * FROM (
        SELECT c.*,
               row_number() OVER (PARTITION BY cliente_id ORDER BY ts_cambio DESC) AS rn
        FROM dea_lab_07_db.cdc_clientes c
        WHERE ts_cambio > coalesce((SELECT max(ts_cambio) FROM dea_lab_07_db.clientes), '')
    ) WHERE rn = 1
) AS s
ON t.cliente_id = s.cliente_id
WHEN MATCHED AND s.op = 'D' THEN DELETE
WHEN MATCHED THEN UPDATE SET
    nombre = s.nombre, email = s.email, ciudad = s.ciudad,
    actualizado = s.actualizado, ts_cambio = s.ts_cambio
WHEN NOT MATCHED AND s.op <> 'D' THEN INSERT
    (cliente_id, nombre, email, ciudad, actualizado, ts_cambio)
    VALUES (s.cliente_id, s.nombre, s.email, s.ciudad, s.actualizado, s.ts_cambio);

-- 4. Debe coincidir con el origen: 991 filas, 50 en Málaga, el cliente 1 con el email cambiado
SELECT count(*) AS filas, count_if(ciudad = 'Málaga') AS en_malaga FROM dea_lab_07_db.clientes;
SELECT * FROM dea_lab_07_db.clientes WHERE cliente_id IN (1, 995, 1001);

-- 5. Auditoría: el histórico completo sigue en cdc_clientes (raw es inmutable)
SELECT op, ts_cambio, email FROM dea_lab_07_db.cdc_clientes WHERE cliente_id = 1 ORDER BY ts_cambio;
SELECT * FROM "dea_lab_07_db"."clientes$snapshots";
