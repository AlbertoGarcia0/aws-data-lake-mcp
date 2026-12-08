# 01 · Data lake serverless: S3 + Glue + Athena + Data Quality

> **Estado:** validado en AWS (reconstruido desde cero el 8-dic-2026 en ~5,5 min vía AWS MCP) · **Coste:** < 0,20 USD por ejecución completa · **Región:** eu-north-1

## El problema

Una empresa recibe ficheros CSV de ventas con errores (duplicados, nulos, negativos, categorías mal escritas). Negocio quiere consultarlos con SQL sin montar servidores y pagando solo por lo que consulta. Hay que guardar el dato original, limpiarlo, comprobar su calidad y dejarlo listo para analizar de forma barata.

## Herramientas y opciones

| Necesidad | Opciones en AWS | Cuándo elegir cada una |
|---|---|---|
| Almacenamiento | **S3**, EBS/EFS, bases de datos | S3 es el estándar para data lakes: barato, ilimitado, desacopla almacenamiento y cómputo. |
| Catálogo de metadatos | **Glue Data Catalog**, Hive metastore en EMR | El Data Catalog es serverless y lo comparten Athena, Glue, EMR y Redshift Spectrum. |
| Descubrir el esquema | **Glue Crawler**, DDL manual (`CREATE EXTERNAL TABLE`), `enableUpdateCatalog` desde el job | Crawler para esquemas desconocidos o cambiantes (mínimo 10 min facturado). DDL si el esquema es fijo. `enableUpdateCatalog` para tablas que escribe tu propio job. |
| Transformar | **Glue (Spark)**, Glue Python Shell, Lambda, EMR, EMR Serverless | Glue para ETL Spark serverless. Lambda para ficheros pequeños (< 15 min, < 10 GB RAM). EMR si necesitas control del clúster o volumen muy alto y constante. |
| Consultar | **Athena**, Redshift Spectrum, Redshift | Athena para consultas ad hoc sobre S3, pago por TB escaneado. Redshift para BI con mucha concurrencia y consultas repetidas. |
| Calidad del dato | **Glue Data Quality (DQDL)**, Deequ, Great Expectations | Glue DQ va integrado en Glue y en el Catalog sin librerías externas. |
| Formato de fichero | CSV/JSON, **Parquet**, ORC, Avro | Parquet u ORC para analítica (columnar y comprimido). Avro para filas y evolución de esquema en streaming. |

## Qué se usa y por qué

- **S3 con zonas `raw/` y `processed/`:** el dato original nunca se modifica, así que siempre se puede reprocesar.
- **Crawler solo para raw:** el CSV llega de fuera. Para processed, el propio job registra la tabla con `enableUpdateCatalog`, y así se ahorra un segundo crawler.
- **Glue Job en clase FLEX con 2 workers G.1X:** es la configuración Spark más barata. Flex es ~35 % más barato a cambio de un arranque no garantizado, aceptable sin SLA.
- **Parquet + Snappy + particiones `anio/mes`:** reduce los datos escaneados por Athena hasta un 98,7 %.
- **Glue Data Quality con cuarentena:** las filas malas no se pierden en silencio, quedan en `quarantine/` con el motivo, y un *circuit breaker* para el job si superan el 10 %.

## Arquitectura

```
 ventas.csv ──► s3://dea-lab-<cuenta>-eun1/raw/ventas/         (CSV, 43 KB, 980 filas con suciedad)
                     │  Glue Crawler ──► dea_lab.raw_ventas
                     │
                     ▼  Glue Job PySpark (Glue 5.0, 2x G.1X, FLEX)
               s3://…/processed/ventas/anio=YYYY/mes=M/*.parquet   (Snappy, 941 filas limpias)
                     │  enableUpdateCatalog ──► dea_lab.processed_ventas (18 particiones)
                     ▼
                 Athena (workgroup dea-lab, salida s3://…/athena-results/, límite 100 MB/consulta)
```

## Solución: estructura de la carpeta

| Ruta | Qué contiene |
|---|---|
| [01_ingesta/generar_y_subir_ventas.py](01_ingesta/generar_y_subir_ventas.py) | Genera el CSV (determinista, semilla 42), crea un bucket seguro y lo sube |
| [02_catalogo/crear_rol_db_crawler.py](02_catalogo/crear_rol_db_crawler.py) | Rol IAM de Glue, base de datos `dea_lab` y crawler de `raw/ventas/` |
| [03_athena/crear_workgroup_y_consultar.py](03_athena/crear_workgroup_y_consultar.py) | Workgroup `dea-lab` con control de coste; ejecuta un `.sql` |
| [03_athena/consultas_raw.sql](03_athena/consultas_raw.sql) | Las 3 consultas sobre raw |
| [03_athena/consultas_processed.sql](03_athena/consultas_processed.sql) | Las mismas consultas sobre processed, más la prueba de poda de particiones |
| [04_etl/glue_job_ventas.py](04_etl/glue_job_ventas.py) | Script PySpark del Glue Job |
| [04_etl/crear_y_lanzar_job.py](04_etl/crear_y_lanzar_job.py) | Crea el job con coste mínimo y lo ejecuta |
| [05_calidad/](05_calidad/) | Ruleset DQDL, job con Data Quality (estandarizar → validar → enrutar a cuarentena), consultas y despliegue |
| [99_limpieza/limpieza.ps1](99_limpieza/limpieza.ps1) | Borra **todos** los recursos (pide confirmación) |
| [prompts/](prompts/README.md) | Prompts para el agente, uno por fase |

> Los `.py` usan boto3 y se pueden ejecutar en local con `python`. Con el agente, su lógica se ejecuta en el sandbox del AWS MCP Server (ver [limitaciones del sandbox](../../README.md#limitaciones-del-sandbox-del-mcp)). Tiempos medidos de la reconstrucción completa: [README raíz](../../README.md#tiempos-medidos-8-de-diciembre-de-2026).

## Recursos creados

| Servicio | Nombre |
|---|---|
| S3 | `dea-lab-<ACCOUNT_ID>-eun1` (privado, SSE-S3, etiqueta `Project=dea-lab`) |
| IAM | Rol `dea-lab-glue-role` (`AWSGlueServiceRole` + política inline solo para el bucket; confianza con `aws:SourceAccount`) |
| Glue | Base de datos `dea_lab`, tablas `raw_ventas` y `processed_ventas`, crawler `dea-lab-raw-ventas-crawler`, job `dea-lab-ventas-raw-to-parquet` |
| Athena | Workgroup `dea-lab` |
| CloudWatch Logs | `/aws-glue/crawlers`, `/aws-glue/jobs/{output,error,logs-v2}` |

Ningún recurso se queda corriendo: el crawler y el job son bajo demanda, sin programación.

## Resultados

### Paso 2: tabla creada por el crawler
`fecha` se infirió como **string** (los crawlers no infieren `date` en CSV), `cantidad` como bigint y `precio` como double. Detectó la cabecera (`skip.header.line.count=1`) y usa SerDe `LazySimpleSerDe`.

### Paso 4: limpieza en el job
980 filas leídas, 941 escritas y **39 descartadas**: duplicados exactos, cantidades nulas o negativas y precios nulos. Además se normalizan `categoria` y `ciudad` (trim e initcap), se tipa `fecha` como date y se añade `importe`.
Duración: 101 s, 202 DPU-segundos, unos 0,016 USD en Flex.

### Comparación de datos escaneados en Athena

| Consulta | raw (CSV) | processed (Parquet) | Ahorro |
|---|---|---|---|
| Ventas por categoría | 42.918 B | 11.626 B | −73 % |
| Top 5 productos | 42.918 B | 14.520 B | −66 % |
| Evolución mensual | 42.918 B | 7.160 B | −83 % |
| Solo marzo 2026 (`WHERE anio=2026 AND mes=3`) | 42.918 B | **556 B** | **−98,7 %** |

Conclusiones:
- **Formato columnar:** Parquet solo lee las columnas que usa la consulta. El CSV se lee siempre entero.
- **Particionado:** con filtro por `anio`/`mes`, Athena lee 1 partición de 18 (*partition pruning*).
- **Ficheros pequeños:** los 18 Parquet ocupan 44,5 KB en total, **más que el CSV**, porque con ficheros diminutos pesa más el metadato de cada fichero que lo que ahorra la compresión. En producción conviene apuntar a ficheros de 128 MB a 1 GB (compactar, menos particiones o `coalesce`).
- **Facturación:** Athena cobra un **mínimo de 10 MB por consulta**, así que aquí todas cuestan lo mismo. El ahorro se nota de verdad con volúmenes de GB o TB.
- Los totales de raw están un poco inflados por los duplicados; los de processed son los correctos.

### Paso 5: AWS Glue Data Quality ([05_calidad/](05_calidad/))

**A) Sobre el Data Catalog:** el ruleset [ruleset_raw_ventas.dqdl](05_calidad/ruleset_raw_ventas.dqdl) evaluado sobre `raw_ventas` obtiene una **puntuación del 45 %** (5 de 11 reglas). Fallan:
- `IsComplete "cantidad"` (98,98 %) e `IsComplete "precio"` (99,49 %)
- `ColumnValues "cantidad" > 0` (hay valores -5 y NULL) y `ColumnValues "precio" > 0` (hay NULL)
- `ColumnValues "categoria" in [...]` (98,47 %, por los valores con espacios y minúsculas)
- `CustomSql` de duplicados

**B) Dentro del ETL** (job `dea-lab-ventas-dq`, patrón *estandarizar → validar → enrutar*):
- Tras estandarizar, la regla de `categoria` **pasa**: esas filas se arreglan, no se rechazan.
- 980 filas: **20 a cuarentena** (2,0 %, por debajo del umbral del 10 %, así que el job continúa) y 941 buenas tras eliminar duplicados, el mismo resultado que el job del paso 4 pero ahora con trazabilidad.
- Las filas en cuarentena quedan en `s3://…/quarantine/ventas/` con la columna `reglas_falladas`. Puedes explorarlas con [consultas_dq.sql](05_calidad/consultas_dq.sql).
- Duración: 129 s, 259 DPU-segundos (Flex).

## Coste (aproximado)

| Concepto | Coste |
|---|---|
| 1 ejecución del crawler (mínimo de 10 min facturado) | ~0,07–0,15 USD |
| 1 ejecución del Glue Job en Flex (202 DPU-s) | ~0,016 USD |
| 8 consultas de Athena (mínimo de 10 MB cada una) | < 0,001 USD |
| S3 (≈100 KB) y CloudWatch Logs | ≈ 0 |
| **Total** | **< 0,20 USD** (cubierto por los créditos del plan gratuito) |

Decisiones de ahorro: 2 workers G.1X (el mínimo para Spark), clase **FLEX**, `MaxRetries=0`, `Timeout=10`, sin job bookmarks, **sin segundo crawler** (el job registra `processed_ventas` con `enableUpdateCatalog`) y un límite de 100 MB por consulta en el workgroup.

## Conceptos del examen que salen en este laboratorio

- **Zonas del data lake** (raw, processed, curated) y diseño de prefijos en S3.
- **Glue Data Catalog** como metastore común (Athena, EMR, Redshift Spectrum).
- **Crawler frente a DDL manual frente a `enableUpdateCatalog`:** cuándo conviene cada uno. Los crawlers tienen un mínimo de 10 min facturado.
- **Classifiers y SerDes:** LazySimpleSerDe para CSV simple, OpenCSVSerDe para CSV con comillas.
- **DynamicFrame frente a DataFrame**, `from_catalog`, `purge_s3_path` para que el job sea idempotente.
- **Worker types** (G.1X = 1 DPU), **Flex frente a Standard**, **job bookmarks** para cargas incrementales.
- **Parquet/ORC + Snappy + particionado** para reducir datos escaneados. Alternativa a estudiar: **partition projection** en Athena, que evita registrar particiones.
- **Workgroups de Athena:** ubicación de resultados forzada, cifrado y *data usage controls*.
- **IAM para servicios:** rol de servicio con mínimo privilegio y protección *confused deputy*.

## Limpieza

```powershell
cd 99_limpieza
powershell -ExecutionPolicy Bypass -File .\limpieza.ps1   # pide escribir BORRAR
```
