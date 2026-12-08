-- Paso 3 - Consultas de ejemplo sobre la tabla RAW (CSV)
-- Workgroup: dea-lab  |  Base de datos: dea_lab
-- Nota: la tabla raw aun contiene suciedad (duplicados, nulos, negativos,
-- categorias con espacios/minusculas). Aqui se normaliza "al vuelo" con trim/lower;
-- en processed ya vendra limpia.

-- 1) Ventas totales por categoria
SELECT lower(trim(categoria))            AS categoria,
       SUM(cantidad)                      AS unidades,
       ROUND(SUM(cantidad * precio), 2)   AS importe_total
FROM dea_lab.raw_ventas
WHERE cantidad > 0 AND precio IS NOT NULL
GROUP BY 1
ORDER BY importe_total DESC;

-- 2) Top 5 productos por importe
SELECT producto,
       SUM(cantidad)                      AS unidades,
       ROUND(SUM(cantidad * precio), 2)   AS importe_total
FROM dea_lab.raw_ventas
WHERE cantidad > 0 AND precio IS NOT NULL
GROUP BY producto
ORDER BY importe_total DESC
LIMIT 5;

-- 3) Evolucion mensual
SELECT date_format(CAST(fecha AS date), '%Y-%m') AS mes,
       COUNT(*)                                   AS lineas,
       ROUND(SUM(cantidad * precio), 2)           AS importe_total
FROM dea_lab.raw_ventas
WHERE cantidad > 0 AND precio IS NOT NULL
GROUP BY 1
ORDER BY 1;
