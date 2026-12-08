# 08 · Data warehouse con Redshift Serverless: modelo en estrella, COPY, MERGE, Spectrum y UNLOAD

> **Estado:** 📝 solo código (Terraform validado con `terraform validate`, no desplegado) · **Motivo:** Redshift Serverless factura por RPU-hora mientras hay consultas (8 RPU como mínimo) y no compensa para practicar con 300 filas · **Coste estimado si se despliega:** unos céntimos por cada minuto de consultas, con un **tope diario de 2 RPU-hora** configurado en Terraform. Si la cuenta es nueva, revisa la prueba gratuita de Redshift Serverless

## El problema

Negocio quiere un cuadro de mando de ventas con muchos usuarios consultando a la vez, respuestas en segundos y siempre las mismas preguntas: ventas por categoría, ciudad y mes. Athena sobre el lake ([proyecto 01](../01-data-lake-serverless/)) funciona, pero cada consulta repite el escaneo y no ofrece la concurrencia ni la latencia de un warehouse. Además, el histórico antiguo debe seguir consultable sin pagar almacenamiento de warehouse.

## Herramientas y opciones

| Opción | Qué es | Cuándo elegirla |
|---|---|---|
| Athena sobre S3 | SQL serverless, pago por TB escaneado | Consultas ad hoc, poca concurrencia, sin infraestructura |
| **Redshift Serverless** | Warehouse columnar MPP que escala en RPU y se para sin consultas | BI con concurrencia y carga irregular. Opción por defecto para empezar con Redshift |
| Redshift aprovisionado (RA3) | Clúster de nodos que dimensionas tú, con instancias reservadas | Carga constante 24/7: con reservas sale más barato que Serverless |
| Redshift Spectrum | Consultar desde Redshift tablas externas en S3 (Glue Data Catalog) | Unir datos calientes del warehouse con datos fríos del lake |
| Zero-ETL hacia Redshift | Replicación gestionada desde Aurora, RDS o DynamoDB | Evitar pipelines de carga desde bases de datos operacionales (ver [proyecto 07](../07-cdc-dms-iceberg/)) |

| Diseño físico en Redshift | Opciones | Regla práctica |
|---|---|---|
| Distribución | `AUTO`, `EVEN`, `KEY`, `ALL` | `ALL` para dimensiones pequeñas; `KEY` en la columna de join más grande si hay un join dominante; si dudas, `AUTO` |
| Ordenación | `SORTKEY` compuesta, `AUTO` | La columna por la que más se filtra (normalmente la fecha): los *zone maps* saltan bloques |
| Compresión | `ENCODE AUTO` | Dejar que Redshift elija (AZ64, ZSTD…) |
| Carga | `COPY` (paralelo desde S3), `INSERT` | Siempre `COPY` para volumen; varios ficheros de tamaño similar para usar todos los slices |
| Upsert | `MERGE`, borrar e insertar en una transacción | `MERGE` para dimensiones; borrar e insertar por rango para hechos |

## Qué se usa y por qué

- **Redshift Serverless con 8 RPU base**, sin acceso público, consultado desde **Query Editor v2** (no hay que abrir puertos). Contraseña de administrador gestionada por Redshift en Secrets Manager (`manage_admin_password`).
- **Freno de coste:** `usage_limit` diario de 2 RPU-hora con acción `deactivate` y `max_query_execution_time` de 10 minutos.
- **Modelo en estrella** (Kimball): `fact_ventas` y las dimensiones `dim_producto` y `dim_ciudad` con claves sustitutas (`IDENTITY`).
- **ELT con staging en texto:** `COPY` carga el CSV sucio tal cual en `stg_ventas` (todo `VARCHAR`) y la limpieza y el tipado se hacen en SQL. Una fila mala ya no aborta la carga.
- **Carga idempotente:**
  - `MERGE` (SCD tipo 1) para las dimensiones.
  - Borrar e insertar por rango de fechas **en una transacción** para los hechos. Relanzar no duplica.
- **Diseño físico explícito:**
  - `DISTSTYLE ALL` en las dimensiones: los joins no redistribuyen datos.
  - `SORTKEY(fecha)` y `DISTSTYLE AUTO` en los hechos.
- **Vista materializada con `AUTO REFRESH`** para el cuadro de mando: la consulta repetida lee un resultado precalculado.
- **Arquitectura por temperatura:** `UNLOAD` a Parquet particionado en S3, y **Spectrum** para seguir consultándolo junto a las tablas internas.

## Arquitectura

```
s3://…/landing/ventas/ventas.csv  (300 filas, CSV sucio del proyecto 05)
        │ COPY … IAM_ROLE default
        ▼
Redshift Serverless  dea-lab-08-wg  (8 RPU, sin acceso público, límite 2 RPU-h/día)
  stg_ventas (VARCHAR) ──limpieza + tipado──► dim_producto, dim_ciudad (DISTSTYLE ALL, MERGE)
                                            └► fact_ventas (SORTKEY fecha, borrar + insertar)
                                                   │
                         mv_ventas_mes (AUTO REFRESH) ◄┤
                                                   │ UNLOAD … FORMAT PARQUET PARTITION BY (anio)
                                                   ▼
                                s3://…/lake/ventas/anio=2026/*.parquet
                                                   │ Glue Data Catalog (dea_lab_08_lake)
                                                   ▼
                                     Spectrum: lake.ventas_hist  (consulta sin cargar)
```

## Solución

| Fichero | Qué hace |
|---|---|
| [terraform/main.tf](terraform/main.tf) | Bucket seguro con el CSV, rol IAM para COPY, UNLOAD y Spectrum, namespace y workgroup Serverless, límite de uso y base de datos de Glue para Spectrum |
| [sql/01_modelo_y_carga.sql](sql/01_modelo_y_carga.sql) | Staging, `COPY`, dimensiones con `MERGE`, hechos con borrar e insertar, `ANALYZE` y `svv_table_info` |
| [sql/02_consultas_spectrum_unload.sql](sql/02_consultas_spectrum_unload.sql) | `EXPLAIN`, vista materializada, `UNLOAD` a Parquet, esquema externo de Spectrum y consumo de RPU (`sys_serverless_usage`) |

```powershell
cd terraform
terraform init
terraform apply
# Consola > Redshift > Query Editor v2 > workgroup dea-lab-08-wg > base de datos dw
# Ejecuta sql/01 y sql/02 sustituyendo <BUCKET> por la salida "bucket"
terraform destroy
```

## Cómo comprobarlo

- **Carga:** `stg_ventas` tiene 300 filas y `fact_ventas` 283. Es el mismo resultado que el ETL de Glue del [proyecto 05](../05-orquestacion-step-functions/), pero hecho en SQL dentro del warehouse (ELT).
- **Idempotencia:** ejecuta otra vez el bloque 3 del paso 1; `fact_ventas` sigue en 283.
- **Plan:** el `EXPLAIN` muestra `DS_DIST_ALL_NONE` en los joins con las dimensiones, es decir, no hay movimiento de datos entre nodos.
- **Spectrum:** la última consulta del bloque 4 devuelve el **mismo total** desde `fact_ventas` y desde `lake.ventas_hist`.
- **Coste:** `sys_serverless_usage` muestra las RPU-hora facturadas por día.

## Ejercicios propuestos

1. Convierte `dim_producto` en **SCD tipo 2** (`valido_desde`, `valido_hasta`, `es_actual`) y comprueba que una venta antigua sigue apuntando a la categoría que tenía entonces.
2. Crea un **datashare** para que otro workgroup consulte `fact_ventas` sin copiarla.
3. Activa **Zero-ETL** desde el RDS del [proyecto 07](../07-cdc-dms-iceberg/) y compara con el pipeline de DMS.
4. Conecta QuickSight (o Power BI) a la vista materializada y mide la diferencia de tiempo frente a la consulta original.

## Conceptos DEA-C01

- Warehouse frente a lake frente a lakehouse; Redshift Serverless frente a aprovisionado; RA3 y Redshift Managed Storage.
- Estilos de distribución, claves de ordenación, compresión, `VACUUM` y `ANALYZE` (automáticos en Redshift moderno).
- `COPY` (paralelismo, manifiestos, `sys_load_error_detail`), `UNLOAD`, Spectrum, *federated queries*, *data sharing*.
- Vistas materializadas, *concurrency scaling*, WLM y colas, *short query acceleration*.
- Modelado dimensional: hechos, dimensiones, claves sustitutas y SCD de tipo 1 y 2.

## Limpieza

```powershell
terraform destroy   # borra workgroup, namespace (sin snapshot final), rol, bucket y base de datos de Glue
```
