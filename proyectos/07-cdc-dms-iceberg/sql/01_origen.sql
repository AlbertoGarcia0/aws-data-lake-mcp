-- Proyecto 07 - Paso 1: tablas en PostgreSQL (origen OLTP) y cambios que DMS debe capturar
-- Conexión:  psql "host=<postgres_host> port=5432 dbname=tienda user=dms_admin sslmode=require"
-- Contraseña: aws secretsmanager get-secret-value --secret-id dea-lab-07/postgres-origen --query SecretString

-- 1. Esquema. Toda tabla replicada por CDC necesita CLAVE PRIMARIA: sin ella DMS no puede aplicar UPDATE/DELETE
CREATE TABLE IF NOT EXISTS clientes (
    cliente_id  integer PRIMARY KEY,
    nombre      text        NOT NULL,
    email       text        NOT NULL,
    ciudad      text,
    actualizado timestamptz NOT NULL DEFAULT now()
);

-- 2. Carga inicial (la verá DMS en la fase full-load, con Op = 'I')
INSERT INTO clientes (cliente_id, nombre, email, ciudad)
SELECT g, 'Cliente ' || g, 'cliente' || g || '@ejemplo.com',
       (ARRAY['Madrid','Barcelona','Valencia','Sevilla','Bilbao'])[1 + g % 5]
FROM generate_series(1, 1000) AS g
ON CONFLICT DO NOTHING;

-- Espera a que la tarea pase a "Replicación en curso" (consola de DMS) antes de seguir.

-- 3. Cambios: estos llegan por CDC, uno por fila, con Op = I/U/D y ts_cambio
INSERT INTO clientes (cliente_id, nombre, email, ciudad)
VALUES (1001, 'Cliente nuevo', 'nuevo@ejemplo.com', 'Zaragoza');

UPDATE clientes SET ciudad = 'Málaga', actualizado = now() WHERE cliente_id BETWEEN 1 AND 50;   -- 50 updates
UPDATE clientes SET email  = 'cambiado@ejemplo.com', actualizado = now() WHERE cliente_id = 1;  -- 2º cambio de la misma fila
DELETE FROM clientes WHERE cliente_id BETWEEN 991 AND 1000;                                    -- 10 deletes (RGPD)

-- 4. Comprobación en el origen: estado final que debe coincidir con la tabla Iceberg del paso 2
SELECT count(*) AS filas, count(*) FILTER (WHERE ciudad = 'Málaga') AS en_malaga FROM clientes;  -- 991 filas, 50 en Málaga

-- 5. Vigila el slot de replicación: si DMS se para, el WAL retenido crece y puede llenar el disco
SELECT slot_name, active, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS wal_retenido
FROM pg_replication_slots;
