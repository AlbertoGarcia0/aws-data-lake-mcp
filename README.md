# Data lake en AWS operado por un agente de IA con el AWS MCP Server

Data lake de ventas completo en **eu-north-1**: S3, Glue Crawler y Data Catalog, Athena, Glue PySpark, Glue Data Quality con cuarentena, Apache Iceberg, optimización de Spark y una demo de streaming. **Todo se ha construido, ejecutado y medido desde Claude Code**: la lógica de los `.py` se ejecuta dentro del sandbox del **AWS MCP Server** (adaptada a su función `call_boto3`), sin Python instalado en local, y los `.ps1` los lanzó el agente con AWS CLI.

El objetivo es enseñar un flujo de trabajo para que el día a día con AWS sea más rápido: tú describes qué quieres, el agente lo construye con unas barreras de seguridad y coste, y tú revisas y validas.

Laboratorio de preparación de la certificación **AWS Certified Data Engineer – Associate (DEA-C01)**.

## Cómo se trabaja con el AWS MCP

```
 Tú (lenguaje natural)
   │
   ▼
 Claude Code ── reglas del proyecto (CLAUDE.md: región, coste, nivel de ayuda)
   │
   ▼  MCP (stdio)
 mcp-proxy-for-aws ── firma SigV4 con tu perfil de AWS CLI (credenciales temporales con `aws login`)
   │
   ▼
 AWS MCP Server (remoto) ── documentación y skills de AWS al día, y ejecución de llamadas a AWS
   │
   ▼
 Tu cuenta de AWS (S3, Glue, Athena, IAM, CloudWatch…)
```

Qué aporta frente a hacerlo a mano:
- **Documentación al día antes de actuar:** las reglas obligan al agente a consultar la documentación y las skills oficiales de AWS antes de cada servicio, en lugar de fiarse de lo que recuerda.
- **Código que queda escrito:** cada paso deja un script (`.py` con boto3 o `.ps1` con AWS CLI) que se puede repetir. No hay clics que se pierden en la consola.
- **Medición integrada:** el mismo agente lanza la consulta, lee `DataScannedInBytes`, los DPU-segundos del job o el plan de Spark, y documenta el resultado.
- **Barreras explícitas:** las reglas de `CLAUDE.md` limitan la región, obligan a explicar cada paso antes de ejecutarlo y a preguntar antes de borrar.

### Configuración

Requisitos: AWS CLI v2, [uv](https://docs.astral.sh/uv/) (para `uvx`) y Claude Code.

```jsonc
// ~/.claude.json  →  "mcpServers"
"aws-mcp": {
  "command": "uvx",
  "args": ["mcp-proxy-for-aws@latest", "https://aws-mcp.us-east-1.api.aws/mcp",
           "--metadata", "INSTALL_SOURCE=aws-cli"],
  "env": { "AWS_MCP_PROXY_PROFILES": "default" }
}
```

```powershell
aws login            # credenciales temporales: no hay claves en el repo ni en un .env
claude               # dentro de esta carpeta, para que cargue CLAUDE.md
```

El endpoint del MCP está en `us-east-1`, pero los recursos se crean en la región del proyecto (`eu-north-1`), como exige `CLAUDE.md`.

### Barreras de seguridad y coste

| Barrera | Dónde |
|---|---|
| Una sola región; nada se crea fuera de ella | [CLAUDE.md](CLAUDE.md) |
| Explicar cada paso antes de ejecutarlo (nivel de ayuda HIGH) | [CLAUDE.md](CLAUDE.md) |
| Bucket privado, SSE-S3 y etiqueta `Project=dea-lab` en todo | [01_ingesta](01_ingesta/generar_y_subir_ventas.py) |
| Rol de Glue con mínimo privilegio y `aws:SourceAccount` | [02_catalogo](02_catalogo/crear_rol_db_crawler.py) |
| Workgroup de Athena que cancela consultas de más de 100 MB | [03_athena](03_athena/crear_workgroup_y_consultar.py) |
| Glue Flex, 2 workers G.1X, `MaxRetries=0`, `Timeout=10` | [04_etl](04_etl/crear_y_lanzar_job.py) |
| Nada programado: el crawler y los jobs solo se ejecutan bajo demanda | Todos los pasos |
| Limpieza total que exige escribir `BORRAR` | [99_limpieza](99_limpieza/limpieza.ps1) |

### Prompts

En [prompts/](prompts/README.md) están los prompts de cada fase, listos para copiar. Cada uno dice qué construir, cómo medirlo y el límite de coste.

### Tiempos medidos (8 de diciembre de 2026)

Reconstrucción completa de los pasos 1 a 5 **desde cero** a través del AWS MCP, borrando antes todo lo que existía. Los tiempos son de reloj, medidos dentro de cada llamada al MCP o leídos de las métricas de Glue y Athena.

| Fase | Qué hace el agente | Tiempo |
|---|---|---|
| Inventario | Revisa 7 servicios (S3, Glue, Athena, IAM, plan de la cuenta) en una sola llamada | 4,3 s |
| Limpieza inicial | Borra 17 recursos y 252 objetos de S3 | 16,9 s |
| 1. Ingesta | Genera 980 filas, crea un bucket seguro (privado, cifrado, etiquetado) y sube el CSV | 6,2 s |
| 2. Catálogo | Rol IAM con mínimo privilegio, base de datos y crawler, más la ejecución del crawler | 15 s + 35 s |
| 3. Athena | Workgroup con límite de coste y 3 consultas sobre raw | 1,4 s + 4,8 s |
| 4. ETL | Crea el Glue Job (Flex) y lo ejecuta | 2,6 s + 103 s (206 DPU-s) |
| 5. Data Quality | Ruleset y evaluación sobre raw, y job con cuarentena, **en paralelo con el paso 4** | 107 s y 89 s (178 DPU-s) |
| Verificación | 7 consultas de Athena, particiones y filas en cuarentena | 18 s |
| Limpieza final | Borra todo y comprueba que no queda nada | 15,6 s |

- **De la creación del bucket a la verificación final pasaron unos 5,5 minutos.** Casi todo ese tiempo es cómputo de Glue (crawler y jobs). Las llamadas a las APIs tardan segundos.
- **Reproducibilidad exacta:** con la semilla fija, todas las cifras coinciden con la primera ejecución del laboratorio. Son 42.918 B en raw, 941 filas limpias, 18 particiones, 556 B al filtrar un mes, una puntuación de DQ del 45 % y 20 filas en cuarentena.
- **Paralelismo:** el agente lanzó a la vez la evaluación de DQ, el ETL y el job de cuarentena, porque son independientes. A mano se suelen hacer uno detrás de otro.
- **Coste estimado de la ejecución:** de 0,15 a 0,20 USD, casi todo del crawler (con un mínimo facturado de 10 min) y de los dos jobs Flex. Es una estimación a partir de los DPU-segundos; la factura real tarda horas en aparecer.

### Limitaciones del sandbox del MCP

El código se ejecuta en un sandbox de Python con restricciones. Durante la medición aparecieron tres:

| Limitación | Cómo se resolvió |
|---|---|
| No se puede usar `import random` | PRNG propio con semilla fija ([01_ingesta](01_ingesta/generar_y_subir_ventas.py)), así que los datos son deterministas |
| No se pueden definir clases (`NameError: __build_class__ not found`) | El PRNG se reescribe con funciones y una lista como estado |
| No hay `StringIO`, `globals()` está bloqueado y no hay acceso a ficheros locales | El CSV se construye con `join`, y los scripts de Glue se suben con una URL prefirmada (`get_presigned_url`) |

Los errores aparecen al instante y el agente los corrige en la siguiente llamada. Aun así, conviene saber que existen antes de escribir código pensado para el sandbox.

## Arquitectura del laboratorio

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

## Estructura de la carpeta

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
| [06_iceberg/iceberg_lab.sql](06_iceberg/iceberg_lab.sql) | Apache Iceberg frente a Parquet sin formato de tabla, en Athena |
| [07_spark/](07_spark/) | Optimización de Spark (poda, broadcast, skew, repartition) y demo de Structured Streaming con checkpoint |
| [99_limpieza/limpieza.ps1](99_limpieza/limpieza.ps1) | Borra **todos** los recursos (pide confirmación) |
| [prompts/](prompts/README.md) | Prompts para el agente, uno por fase |

> Los `.py` usan boto3 y también se pueden ejecutar en local con `python`. En el laboratorio se ejecutaron con el mismo código dentro del AWS MCP Server, porque no hay Python local.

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

### Paso 7: optimización de Spark y streaming ([07_spark/](07_spark/))
Kinesis y Firehose están bloqueados por la SCP del plan gratuito, así que el streaming se simula con **Spark Structured Streaming** leyendo JSON de S3.
- **Streaming:** en la ejecución 1, `naive` escribe 200 filas (20 duplicadas) y `dedup` 180. En la ejecución 2, gracias al **checkpoint**, solo se procesa `lote3`: `naive` 60 filas y `dedup` 50, porque los 10 reintentos se descartan con el estado guardado en el checkpoint.
- **Poda:** filtrar por `anio/mes` lee 1 carpeta (`PartitionFilters`); filtrar por `fecha` lee la tabla entera con `PushedFilters`.
- **Joins:** una dimensión creada desde una lista local **no tiene estadísticas**, así que el plan inicial es SortMergeJoin. Con el hint `F.broadcast()` pasa a BroadcastHashJoin (1,7 s frente a 3,3 s).
- **Skew:** `repartition(8, ciudad)` deja una partición con el 80 % de las filas. Con *salting*, la mayor baja al 23 %.
- **repartition frente a coalesce:** `Exchange RoundRobinPartitioning` (hay shuffle) frente a `Coalesce` (no lo hay).

## Coste de los pasos 1 a 4 (aproximado)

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
