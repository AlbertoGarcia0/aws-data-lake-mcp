-- Proyecto 08 - Paso 1: modelo en estrella, COPY a staging y carga idempotente
-- Ejecutar en Query Editor v2 conectado al workgroup dea-lab-08-wg, base de datos dw
-- Sustituye <BUCKET> por la salida "bucket" de Terraform

-- ============================================================ 1. Staging: todo texto, tal cual llega
-- Tipar en el COPY hace que una sola fila sucia aborte la carga; aquí se tipa después, con control
CREATE TABLE IF NOT EXISTS stg_ventas (
    fecha     varchar(20),
    producto  varchar(100),
    categoria varchar(100),
    cantidad  varchar(20),
    precio    varchar(20),
    ciudad    varchar(100)
);

TRUNCATE stg_ventas;

COPY stg_ventas
FROM 's3://<BUCKET>/landing/ventas/'
IAM_ROLE default
FORMAT AS CSV
IGNOREHEADER 1;

-- Si COPY falla, el motivo exacto por fila está aquí:
SELECT * FROM sys_load_error_detail ORDER BY start_time DESC LIMIT 10;

SELECT count(*) AS filas_staging FROM stg_ventas;   -- 300

-- ============================================================ 2. Dimensiones (pequeñas → DISTSTYLE ALL)
-- ALL copia la tabla entera en cada nodo: los joins con la tabla de hechos no mueven datos
CREATE TABLE IF NOT EXISTS dim_producto (
    producto_sk bigint IDENTITY(1, 1),
    producto    varchar(100) NOT NULL,
    categoria   varchar(100) NOT NULL,
    PRIMARY KEY (producto_sk)        -- informativa: Redshift NO la hace cumplir
)
DISTSTYLE ALL
SORTKEY (producto);

CREATE TABLE IF NOT EXISTS dim_ciudad (
    ciudad_sk bigint IDENTITY(1, 1),
    ciudad    varchar(100) NOT NULL,
    PRIMARY KEY (ciudad_sk)
)
DISTSTYLE ALL;

-- SCD tipo 1 con MERGE: si cambia la categoría de un producto, se sobrescribe
MERGE INTO dim_producto
USING (
    SELECT DISTINCT trim(producto) AS producto, initcap(trim(categoria)) AS categoria
    FROM stg_ventas
) s
ON dim_producto.producto = s.producto
WHEN MATCHED THEN UPDATE SET categoria = s.categoria
WHEN NOT MATCHED THEN INSERT (producto, categoria) VALUES (s.producto, s.categoria);

MERGE INTO dim_ciudad
USING (SELECT DISTINCT initcap(trim(ciudad)) AS ciudad FROM stg_ventas) s
ON dim_ciudad.ciudad = s.ciudad
WHEN MATCHED THEN UPDATE SET ciudad = s.ciudad
WHEN NOT MATCHED THEN INSERT (ciudad) VALUES (s.ciudad);

-- ============================================================ 3. Hechos
-- SORTKEY(fecha): los filtros por rango de fechas saltan bloques enteros (zone maps)
-- DISTSTYLE AUTO: Redshift elige y ajusta la distribución según el uso real
CREATE TABLE IF NOT EXISTS fact_ventas (
    fecha       date          NOT NULL,
    producto_sk bigint        NOT NULL,
    ciudad_sk   bigint        NOT NULL,
    cantidad    integer       NOT NULL,
    precio      decimal(10,2) NOT NULL,
    importe     decimal(12,2) NOT NULL,
    cargado_en  timestamp     DEFAULT getdate()
)
DISTSTYLE AUTO
SORTKEY (fecha);

-- Carga idempotente: borrar e insertar el rango de fechas del lote EN UNA TRANSACCIÓN.
-- Relanzar el script deja el mismo resultado (no duplica). Las filas sucias se descartan aquí.
-- nullif(...,'') antes del cast: ''::int daría error y abortaría la transacción.
BEGIN;

DELETE FROM fact_ventas
WHERE fecha BETWEEN (SELECT min(fecha::date) FROM stg_ventas)
                AND (SELECT max(fecha::date) FROM stg_ventas);

INSERT INTO fact_ventas (fecha, producto_sk, ciudad_sk, cantidad, precio, importe)
SELECT s.fecha::date,
       p.producto_sk,
       c.ciudad_sk,
       nullif(s.cantidad, '')::int,
       nullif(s.precio, '')::decimal(10,2),
       nullif(s.cantidad, '')::int * nullif(s.precio, '')::decimal(10,2)
FROM stg_ventas s
JOIN dim_producto p ON p.producto = trim(s.producto)
JOIN dim_ciudad   c ON c.ciudad   = initcap(trim(s.ciudad))
WHERE nullif(s.cantidad, '')::int > 0
  AND nullif(s.precio, '') IS NOT NULL;

END;

SELECT count(*) AS filas_hechos FROM fact_ventas;   -- 283: 300 menos 17 filas sucias (igual que el ETL del proyecto 05)

-- ============================================================ 4. Mantenimiento y diseño físico
ANALYZE fact_ventas;   -- estadísticas para el optimizador (Redshift también lo hace solo: auto analyze)

-- Distribución elegida, sesgo entre slices y porcentaje sin ordenar
SELECT "table", diststyle, sortkey1, skew_rows, unsorted, tbl_rows
FROM svv_table_info
WHERE "table" IN ('fact_ventas', 'dim_producto', 'dim_ciudad');
