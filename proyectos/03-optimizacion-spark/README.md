# 03 · Optimización de Spark en Glue y streaming simulado

> **Estado:** validado en AWS (paso 7 del laboratorio original) · **Coste:** ~0,05-0,08 USD (3 ejecuciones Flex de 2 workers G.1X) · **Requisito:** las tablas del [proyecto 01](../01-data-lake-serverless/)

## El problema

Un job de Glue tarda mucho y cuesta más de lo previsto. Antes de subir el número de workers hay que saber **por qué** es lento: si lee datos de más, si hace un shuffle innecesario, si una clave concentra casi todas las filas (*skew*) o si escribe miles de ficheros pequeños. Además llega un flujo de pagos con reintentos duplicados, y cada pago se tiene que procesar una sola vez aunque el job se reinicie.

## Herramientas y opciones

| Problema | Técnicas | Cómo se ve en el plan (`explain`) |
|---|---|---|
| Leer de más | Poda de particiones y de columnas, *predicate pushdown* | `PartitionFilters`, `PushedFilters`, `ReadSchema` |
| Join caro | **Broadcast join** (tabla pequeña replicada) frente a Sort-Merge Join | `BroadcastHashJoin` frente a `SortMergeJoin` + `Exchange` |
| Skew | *Salting*, AQE (`spark.sql.adaptive.skewJoin.enabled`) | Una tarea mucho más lenta que el resto en la Spark UI |
| Número de ficheros | `repartition(n)` (con shuffle) frente a `coalesce(n)` (sin shuffle) | `Exchange RoundRobinPartitioning` frente a `Coalesce` |
| Streaming | Kinesis + Glue Streaming, MSK + Spark, **Structured Streaming sobre S3** | Checkpoint, watermark, micro-batches |

| Opción de streaming en AWS | Cuándo |
|---|---|
| Kinesis Data Streams + Glue o Flink | Latencia de segundos, orden por clave (ver el [proyecto 06](../06-streaming-kinesis/)) |
| Amazon MSK (Kafka) | Ya hay un ecosistema Kafka o se necesita retención larga y muchos consumidores |
| Structured Streaming con `availableNow` sobre S3 | Micro-batches baratos sin servicios de streaming. **Es lo que se usa aquí**, porque Kinesis y Firehose están bloqueados en el plan gratuito |

## Qué se usa y por qué

- **Planes de ejecución reales:** cada demo imprime `explain()` y tiempos, así que la optimización se demuestra con datos.
- **Trigger `availableNow`:** procesa lo pendiente y **termina**. No hay un clúster encendido esperando datos, así que no cuesta nada mientras no se ejecuta.
- **`dropDuplicatesWithinWatermark(pago_id)` + checkpoint:** hacen el proceso idempotente aunque el productor reintente y el job se relance (*at-least-once* en la entrada, sin duplicados en la salida).

## Arquitectura

```
                    ┌─ dea-lab-spark-opt ─────── explain(): poda, broadcast, skew, repartition
dea_lab.processed ──┤
                    └─ (tablas del proyecto 01)

s3://…/stream/entrada/lote1..3.json ─► dea-lab-streaming-demo (Structured Streaming, availableNow)
                                         ├─ naive  → escribe todo (con duplicados)
                                         └─ dedup  → watermark 1 h + dropDuplicatesWithinWatermark
                                         checkpoint en S3: al relanzar solo procesa lo nuevo
```

## Solución

| Fichero | Qué hace |
|---|---|
| [glue_job_spark_opt.py](glue_job_spark_opt.py) | 4 demos con planes de ejecución: poda, broadcast frente a SMJ, skew con salting, repartition frente a coalesce |
| [glue_job_streaming_demo.py](glue_job_streaming_demo.py) | Streaming con micro-batches, checkpoint, watermark y deduplicación |
| [desplegar_spark.ps1](desplegar_spark.ps1) | Genera 3 lotes JSON con duplicados, crea los dos jobs y los ejecuta en el orden necesario para ver el checkpoint |

```powershell
powershell -ExecutionPolicy Bypass -File .\desplegar_spark.ps1
```

## Resultados

- **Streaming:** en la ejecución 1, `naive` escribe 200 filas (20 duplicadas) y `dedup` 180. En la ejecución 2, gracias al **checkpoint**, solo se procesa `lote3`: `naive` 60 filas y `dedup` 50, porque los 10 reintentos se descartan con el estado guardado en el checkpoint.
- **Poda:** filtrar por `anio/mes` lee 1 carpeta (`PartitionFilters`); filtrar por `fecha` lee la tabla entera con `PushedFilters`.
- **Joins:** una dimensión creada desde una lista local **no tiene estadísticas**, así que el plan inicial es SortMergeJoin. Con el hint `F.broadcast()` pasa a BroadcastHashJoin (1,7 s frente a 3,3 s).
- **Skew:** `repartition(8, ciudad)` deja una partición con el 80 % de las filas. Con *salting*, la mayor baja al 23 %.
- **repartition frente a coalesce:** `Exchange RoundRobinPartitioning` (hay shuffle) frente a `Coalesce` (no lo hay).

## Conceptos DEA-C01

- Worker types (G.1X, G.2X…), autoscaling de Glue, Flex frente a Standard.
- Ficheros pequeños: objetivo de 128 MB a 1 GB por fichero; `coalesce` antes de escribir.
- *Pushdown predicates* en `from_catalog(push_down_predicate=…)` y job bookmarks para cargas incrementales.
- Semánticas de entrega: *at-most-once*, *at-least-once*, *exactly-once* (idempotencia en el destino).

## Limpieza

Los jobs `dea-lab-spark-opt` y `dea-lab-streaming-demo` y el prefijo `stream/` los borra [limpieza.ps1](../01-data-lake-serverless/99_limpieza/limpieza.ps1) del proyecto 01.
