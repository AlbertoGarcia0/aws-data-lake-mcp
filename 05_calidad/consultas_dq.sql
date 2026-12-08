-- Sustituye <ACCOUNT_ID> por el ID de tu cuenta (aws sts get-caller-identity --query Account).
-- Paso 5 - Explorar los resultados de Data Quality en Athena (workgroup dea-lab)

-- 1) Registrar la cuarentena como tabla (DDL: solo metadatos, no escanea datos)
CREATE EXTERNAL TABLE IF NOT EXISTS dea_lab.quarantine_ventas (
    fecha            date,
    producto         string,
    categoria        string,
    cantidad         int,
    precio           double,
    ciudad           string,
    reglas_falladas  array<string>,
    fecha_cuarentena timestamp
)
STORED AS PARQUET
LOCATION 's3://dea-lab-<ACCOUNT_ID>-eun1/quarantine/ventas/';

-- 2) Por que se ha rechazado cada fila
SELECT fecha, producto, cantidad, precio, reglas_falladas
FROM dea_lab.quarantine_ventas
ORDER BY fecha;

-- 3) Cuantas filas falla cada regla
SELECT regla, COUNT(*) AS filas
FROM dea_lab.quarantine_ventas
CROSS JOIN UNNEST(reglas_falladas) AS t(regla)
GROUP BY regla
ORDER BY filas DESC;

-- 4) Comparar el job "silencioso" (paso 4) con el job con DQ (paso 5): deberian coincidir
SELECT 'processed_ventas'    AS tabla, COUNT(*) AS filas, ROUND(SUM(importe), 2) AS importe FROM dea_lab.processed_ventas
UNION ALL
SELECT 'processed_ventas_dq' AS tabla, COUNT(*) AS filas, ROUND(SUM(importe), 2) AS importe FROM dea_lab.processed_ventas_dq;
