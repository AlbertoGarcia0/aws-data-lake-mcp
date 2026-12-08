-- Proyecto 08 - Paso 2: consultas de BI, vista materializada, UNLOAD al lake y Spectrum
-- Sustituye <BUCKET> por la salida "bucket" de Terraform

-- ============================================================ 1. Consulta de BI y su plan
-- En el plan, los joins con dimensiones DISTSTYLE ALL aparecen como DS_DIST_ALL_NONE: no hay redistribución
EXPLAIN
SELECT p.categoria, c.ciudad, date_trunc('month', f.fecha) AS mes, sum(f.importe) AS ventas
FROM fact_ventas f
JOIN dim_producto p ON p.producto_sk = f.producto_sk
JOIN dim_ciudad   c ON c.ciudad_sk   = f.ciudad_sk
WHERE f.fecha >= '2026-01-01'
GROUP BY 1, 2, 3;

-- ============================================================ 2. Vista materializada para el cuadro de mando
-- AUTO REFRESH: Redshift la actualiza (de forma incremental si puede) cuando cambian las tablas base
CREATE MATERIALIZED VIEW mv_ventas_mes
AUTO REFRESH YES
AS
SELECT p.categoria, date_trunc('month', f.fecha) AS mes, sum(f.importe) AS ventas, sum(f.cantidad) AS unidades
FROM fact_ventas f
JOIN dim_producto p ON p.producto_sk = f.producto_sk
GROUP BY 1, 2;

SELECT * FROM mv_ventas_mes ORDER BY mes, ventas DESC;

-- ============================================================ 3. UNLOAD: datos fríos del warehouse al lake en Parquet
-- Patrón de coste: lo antiguo sale a S3 (barato) y se sigue consultando con Spectrum
UNLOAD ('
    SELECT f.fecha, p.producto, p.categoria, c.ciudad, f.cantidad, f.precio, f.importe,
           extract(year FROM f.fecha) AS anio
    FROM fact_ventas f
    JOIN dim_producto p ON p.producto_sk = f.producto_sk
    JOIN dim_ciudad   c ON c.ciudad_sk   = f.ciudad_sk
')
TO 's3://<BUCKET>/lake/ventas/'
IAM_ROLE default
FORMAT AS PARQUET
PARTITION BY (anio)
ALLOWOVERWRITE;

-- ============================================================ 4. Redshift Spectrum: consultar el lake sin cargarlo
CREATE EXTERNAL SCHEMA IF NOT EXISTS lake
FROM DATA CATALOG
DATABASE 'dea_lab_08_lake'
IAM_ROLE default;

CREATE EXTERNAL TABLE lake.ventas_hist (
    fecha     date,
    producto  varchar(100),
    categoria varchar(100),
    ciudad    varchar(100),
    cantidad  integer,
    precio    decimal(10,2),
    importe   decimal(12,2)
)
PARTITIONED BY (anio int)
STORED AS PARQUET
LOCATION 's3://<BUCKET>/lake/ventas/';

-- Registrar la partición que escribió UNLOAD (los datos de ejemplo son todos de 2026)
ALTER TABLE lake.ventas_hist ADD IF NOT EXISTS PARTITION (anio = 2026) LOCATION 's3://<BUCKET>/lake/ventas/anio=2026/';

-- Mismo total desde el warehouse (caliente) y desde S3 (frío): deben coincidir
SELECT 'redshift' AS origen, sum(importe) AS total FROM fact_ventas
UNION ALL
SELECT 'spectrum', sum(importe) FROM lake.ventas_hist;

-- ============================================================ 5. Coste: qué consumió cada consulta (Serverless)
SELECT query_id, status, elapsed_time / 1000000.0 AS segundos, substring(query_text, 1, 60) AS consulta
FROM sys_query_history
ORDER BY start_time DESC
LIMIT 15;

SELECT trunc(start_time) AS dia, sum(charged_seconds) / 3600.0 AS rpu_horas_facturadas
FROM sys_serverless_usage
GROUP BY 1 ORDER BY 1 DESC;
