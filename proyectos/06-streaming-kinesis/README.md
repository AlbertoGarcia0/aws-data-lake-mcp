# 06 · Streaming en tiempo real: Kinesis Data Streams → Lambda + Firehose → Iceberg

> **Estado:** 📝 solo código (Terraform validado con `terraform validate`, no desplegado) · **Motivo:** Kinesis Data Streams y Firehose están bloqueados por una SCP en el plan gratuito de la cuenta · **Coste estimado si se despliega:** ~0,05-0,10 USD por hora con el stream bajo demanda y unos minutos de tráfico

## El problema

Una pasarela de pagos emite cada pago en el momento en que ocurre. Negocio quiere dos cosas a la vez:

1. **Aviso en segundos** cuando entra un pago sospechoso (importe alto), sin esperar al lote de la noche.
2. **Histórico consultable con SQL** de todos los pagos, sin duplicados aunque el productor reintente envíos, y sin montar ni operar un clúster.

## Herramientas y opciones

| Necesidad | Opciones en AWS | Cuándo elegir cada una |
|---|---|---|
| Transporte del stream | **Kinesis Data Streams (KDS)**, Amazon MSK (Kafka), SQS | KDS: serverless, orden por clave, varios consumidores, retención de 24 h a 365 días. MSK: ya hay ecosistema Kafka, Kafka Connect o muchos consumidores. SQS: colas de trabajo sin orden global ni relectura |
| Capacidad de KDS | **Bajo demanda**, aprovisionado (shards) | Bajo demanda si el tráfico es irregular o desconocido. Aprovisionado (1 MB/s o 1.000 registros/s de entrada por shard) si es estable y alto: sale más barato |
| Entrega a destino sin código | **Amazon Data Firehose** | Buffer y entrega a S3, **Iceberg**, Redshift, OpenSearch o Snowflake, con conversión a Parquet y particionado dinámico. Latencia mínima de unos segundos (buffer) |
| Lógica por evento | **Lambda** (event source mapping), Managed Service for Apache Flink, KCL en contenedores | Lambda: reglas simples y sin estado. Flink: ventanas, joins entre streams y estado grande (SQL o Java). KCL: control total, pero lo operas tú |
| Formato en el lake | JSON en S3, Parquet, **Iceberg** | Iceberg permite *upserts* (deduplicar por clave) y *time travel*. Parquet solo añade ficheros |

| | Lambda + KDS | Managed Flink |
|---|---|---|
| Estado entre eventos | No (cada lote es independiente) | Sí: ventanas, agregados, *joins* |
| Coste en reposo | 0 | KPU-hora mientras la aplicación corre |
| Curva de aprendizaje | Baja | Alta |
| Úsalo para | Filtrar, enriquecer, alertar por evento | "Más de 3 pagos del mismo cliente en 1 minuto" |

## Qué se usa y por qué

- **KDS en modo bajo demanda:** no hay que dimensionar shards para un tráfico que no conocemos. La clave de partición es `cliente_id`, así que los pagos de un cliente llegan **en orden** (Kinesis garantiza orden por shard, no global).
- **Dos consumidores independientes del mismo stream** (*fan-out*): la Lambda alerta y Firehose archiva. Si la Lambda falla, el archivo no se para, y al revés.
- **Firehose con destino Iceberg, `unique_keys = ["pago_id"]` y operación `update`:** los reintentos del productor generan duplicados (*at-least-once*). Ojo: la clave única **sola no deduplica**, porque sin operación Firehose hace `insert`. Hay que pedir `update` con una expresión JQ (procesador `MetadataExtraction`). Entonces Firehose hace un *upsert* (fichero de borrado + fila nueva, *merge-on-read*) y la tabla queda con un pago por `pago_id`, sin un job de deduplicación aparte. El precio: más ficheros de borrado que compactar. Si los duplicados no importan, `insert` (*append-only*) es más rápido.
- **Lambda con el event source mapping bien configurado**, que es donde suelen fallar estos pipelines:
  - `ReportBatchItemFailures`: si falla un registro, se reintenta **desde ese registro**, no el lote entero.
  - `bisect_batch_on_function_error`: parte el lote en dos para aislar el registro venenoso.
  - `maximum_retry_attempts = 3` y `maximum_record_age_in_seconds = 3600`: con los valores por defecto (reintentos infinitos), un único registro corrupto **bloquea el shard** hasta que caduca (24 h).
  - `on_failure` → SQS: los registros descartados no se pierden; quedan en una DLQ para investigarlos.
- **Alarmas** sobre `IteratorAge` (la Lambda va retrasada respecto al stream) y sobre mensajes en la DLQ.
- **Cifrado en todo:** KDS con KMS (clave gestionada por AWS), S3 con SSE-S3 y TLS obligatorio, SQS con SSE.

## Arquitectura

```
productor.py (boto3 PutRecords, clave = cliente_id, ~2 % de reenvíos)
        │
        ▼
Kinesis Data Streams  dea-lab-06-pagos  (ON_DEMAND, 24 h, KMS)
        │                                   │
        │ event source mapping              │ fuente de Firehose
        ▼                                   ▼
Lambda detector (python3.13 arm64)     Amazon Data Firehose (buffer 60 s / 64 MB)
  importe > 500 → SNS                    destino Iceberg, upsert por pago_id
  fallos → SQS DLQ                              │
        │                                       ▼
        ▼                              S3 iceberg/pagos  +  Glue Data Catalog (dea_lab_06_db.pagos)
  email "pagos sospechosos"                     │
                                                ▼
                                         Athena (consultas.sql)
Alarmas: IteratorAge > 60 s, DLQ con mensajes → SNS
```

## Solución

| Fichero | Qué hace |
|---|---|
| [productor/productor.py](productor/productor.py) | Simula pagos con `PutRecords` en lotes, reintenta **solo** los registros fallidos con *backoff* exponencial y reenvía un ~2 % para probar la deduplicación |
| [lambda/detector.py](lambda/detector.py) | Decodifica los registros (base64), detecta importes altos, publica un único aviso por lote y devuelve `batchItemFailures` |
| [terraform/main.tf](terraform/main.tf) | Stream, bucket seguro, base de datos y tabla Iceberg en Glue, Firehose a Iceberg (upsert por `pago_id` con JQ), Lambda con su mapping, SNS, DLQ, 2 roles IAM de mínimo privilegio y 2 alarmas |
| [consultas.sql](consultas.sql) | Llegada por minuto, comprobación de duplicados, sospechosos, snapshots y ficheros pequeños, `OPTIMIZE` |

```powershell
cd terraform
copy terraform.tfvars.example terraform.tfvars   # opcional: tu email para los avisos
terraform init
terraform apply
python ..\productor\productor.py --stream dea-lab-06-pagos --segundos 60 --por-segundo 20
# espera ~1-2 min (buffer de Firehose) y lanza consultas.sql en Athena
terraform destroy
```

## Cómo comprobarlo

- **Alerta en segundos:** el email llega antes de que Firehose haya escrito nada en S3. La métrica `IteratorAge` de la Lambda debe estar en milisegundos.
- **Sin duplicados:** la consulta 2 devuelve `filas = pagos_unicos`, aunque el productor reenvió un 2 %.
- **Ritmo de escritura:** `$snapshots` muestra un commit por cada vaciado del buffer (cada 60 s).
- **Coste de la frescura:** `$files` muestra muchos ficheros pequeños. Subir `buffer_segundos` a 300-900 reduce ficheros a cambio de latencia; la compactación automática del Data Catalog los junta después.
- **Registro venenoso:** envía un registro que no sea JSON con la consola o la CLI. La Lambda lo reporta como fallo, el mapping lo reintenta 3 veces y lo manda a la DLQ; la alarma avisa y el resto del shard sigue avanzando.

## Ejercicios propuestos

1. Sustituye la regla de la Lambda por una ventana en **Managed Flink** (Flink SQL): "más de 3 pagos del mismo cliente en 1 minuto".
2. Añade una Lambda de **transformación en Firehose** que enmascare `cliente_id` (PII) antes de escribir.
3. Activa **enhanced fan-out** para la Lambda y compara la latencia: cada consumidor obtiene 2 MB/s propios por shard.
4. Cambia a **modo aprovisionado** con 1 shard y fuerza `ProvisionedThroughputExceededException` subiendo `--por-segundo`; observa los reintentos del productor.

## Conceptos DEA-C01

- KDS frente a Firehose frente a MSK frente a SQS; modos bajo demanda y aprovisionado; límites por shard (1 MB/s y 1.000 registros/s de entrada, 2 MB/s de salida).
- Claves de partición, *hot shards*, orden por clave; *resharding* (split y merge).
- Consumidores: estándar (2 MB/s compartidos por shard) frente a *enhanced fan-out* (2 MB/s por consumidor).
- Event source mapping: tamaño de lote, ventana de batching, `ParallelizationFactor`, *bisect*, destino en fallo, `ReportBatchItemFailures`.
- Firehose: buffer por tamaño y tiempo, conversión de formato, particionado dinámico, destinos Iceberg y S3, prefijo de errores.
- Semánticas de entrega (*at-least-once*) e idempotencia en el destino.

## Limpieza

```powershell
terraform destroy   # borra el stream (deja de facturar por hora), Firehose, la Lambda, la tabla y el bucket
```
