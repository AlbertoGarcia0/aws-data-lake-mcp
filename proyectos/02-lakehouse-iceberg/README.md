# 02 · Lakehouse con Apache Iceberg en Athena

> **Estado:** probado en el laboratorio original (paso 6), sin cifras guardadas · **Coste:** ≈ 0 (consultas de KB, mínimo de 10 MB por consulta en Athena) · **Requisito:** las tablas del [proyecto 01](../01-data-lake-serverless/)

## El problema

En el proyecto 01, los datos de `processed/` son Parquet sin formato de tabla. Para corregir una sola fila hay que reescribir la partición entera, no se puede hacer un *upsert* de los cambios que llegan de una base de datos, no hay forma de ver la tabla "como estaba ayer" y añadir una columna obliga a recrear la tabla. Un regulador pide además borrar los datos de un cliente concreto (RGPD).

## Herramientas y opciones

| Opción | Qué es | Cuándo elegirla |
|---|---|---|
| Parquet sin formato de tabla (Hive) | Ficheros en carpetas, particiones en el Catalog | Datos que solo se añaden (*append-only*) y se reprocesan por partición completa |
| **Apache Iceberg** | Formato de tabla abierto: snapshots, ACID, *hidden partitioning* | Opción por defecto en AWS: soporte nativo en Athena, Glue, EMR, Redshift y Firehose, y tablas gestionadas en **S3 Tables** |
| Delta Lake | Formato de tabla de Databricks | Si el ecosistema es Databricks |
| Apache Hudi | Formato orientado a upserts e ingesta incremental | CDC con muchas actualizaciones y lecturas *merge-on-read* (menos habitual hoy) |
| Amazon S3 Tables | Buckets de tablas Iceberg gestionadas, con compactación automática | Cuando no quieres operar tú el mantenimiento (`OPTIMIZE`/`VACUUM`) |

## Qué se usa y por qué

- **Iceberg creado desde Athena:** sin clústeres ni Spark, y se ve cada operación con SQL.
- **`PARTITIONED BY (month(fecha))`:** con el *hidden partitioning*, el usuario filtra por `fecha` y no necesita conocer columnas técnicas como `anio` o `mes`.
- **Mantenimiento manual (`OPTIMIZE` y `VACUUM`):** para entender qué automatizan S3 Tables o la compactación automática de Glue.

## Arquitectura

```
dea_lab.processed_ventas (Parquet/Hive)
        │  INSERT INTO … SELECT  (snapshot 1)
        ▼
dea_lab.ventas_iceberg  ── s3://…/iceberg/ventas/
   ├── data/      ficheros Parquet
   └── metadata/  snapshots, manifests (cada escritura = snapshot nuevo)
        UPDATE / DELETE / MERGE → snapshots 2, 3, 4…
        FOR VERSION AS OF / FOR TIMESTAMP AS OF → time travel
```

## Solución

[iceberg_lab.sql](iceberg_lab.sql): bloques numerados que se ejecutan en orden en Athena (workgroup `dea-lab`). Sustituye `<ACCOUNT_ID>` por el ID de tu cuenta.

| Bloque | Qué demuestra |
|---|---|
| 0 | `UPDATE` sobre Parquet sin formato de tabla **falla** |
| 1-3 | Crear la tabla con *hidden partitioning*, carga inicial y tabla de metadatos `$snapshots` |
| 4 | ACID: `UPDATE` de un descuento y `DELETE` para el derecho al olvido |
| 5 | `MERGE INTO` (upsert): el patrón que usa el CDC (ver el [proyecto 07](../07-cdc-dms-iceberg/)) |
| 6 | *Time travel* por `snapshot_id` y por fecha y hora |
| 7 | Evolución del esquema: `ADD COLUMNS` sin reescribir ficheros |
| 8 | Ficheros pequeños (`$files`), `OPTIMIZE … BIN_PACK` y `VACUUM` |

## Cómo comprobarlo

- Tras el bloque 4, `$snapshots` muestra operaciones `overwrite` y `delete`.
- La consulta con `FOR VERSION AS OF <snapshot 1>` devuelve las filas y el importe de antes de los cambios.
- El número de ficheros de `$files` baja después de `OPTIMIZE`.

## Conceptos DEA-C01

- Formatos de tabla abiertos (Iceberg, Hudi, Delta) frente a Hive: ACID sobre S3.
- *Copy-on-write* frente a *merge-on-read*. Athena escribe borrados como *position deletes* (merge-on-read), y `OPTIMIZE` los aplica.
- Retención: `VACUUM` expira snapshots (5 días por defecto) y eso limita el *time travel*.
- S3 Tables y la compactación automática como alternativa gestionada.

## Limpieza

```sql
DROP TABLE dea_lab.ventas_iceberg;   -- en tablas Iceberg, Athena borra también los datos
```
