-- Paso 4 - Mismas consultas sobre la tabla PROCESSED (Parquet particionado)
-- Ya no hace falta limpiar al vuelo: los datos vienen limpios y tipados.

-- 1) Ventas totales por categoria
SELECT categoria, SUM(cantidad) AS unidades, ROUND(SUM(importe), 2) AS importe_total
FROM dea_lab.processed_ventas
GROUP BY categoria
ORDER BY importe_total DESC;

-- 2) Top 5 productos por importe
SELECT producto, SUM(cantidad) AS unidades, ROUND(SUM(importe), 2) AS importe_total
FROM dea_lab.processed_ventas
GROUP BY producto
ORDER BY importe_total DESC
LIMIT 5;

-- 3) Evolucion mensual (usa las columnas de particion)
SELECT anio, mes, COUNT(*) AS lineas, ROUND(SUM(importe), 2) AS importe_total
FROM dea_lab.processed_ventas
GROUP BY anio, mes
ORDER BY anio, mes;

-- 4) Poda de particiones: solo marzo de 2026 (lee 1 de 18 particiones)
SELECT categoria, ROUND(SUM(importe), 2) AS importe_total
FROM dea_lab.processed_ventas
WHERE anio = 2026 AND mes = 3
GROUP BY categoria;

-- 4b) Equivalente en RAW: no tiene particiones => escanea el CSV completo
SELECT lower(trim(categoria)) AS categoria, ROUND(SUM(cantidad * precio), 2) AS importe_total
FROM dea_lab.raw_ventas
WHERE fecha LIKE '2026-03-%' AND cantidad > 0 AND precio IS NOT NULL
GROUP BY 1;
