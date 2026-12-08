"""
Paso 7b - Demo de STREAMING sin Kinesis: Spark Structured Streaming leyendo
ficheros JSON que "van llegando" a s3://<bucket>/stream/entrada/

Conceptos que se ven en el log ([dea-lab-stream]):
  - Micro-batches: maxFilesPerTrigger=1 -> cada fichero es un micro-batch
  - Checkpoint: al relanzar el job NO se reprocesan ficheros ya leidos
  - At-least-once: los lotes traen pagos repetidos (reintentos del productor)
  - Idempotencia: dropDuplicatesWithinWatermark(pago_id) + watermark de 1 h
  - Trigger availableNow: procesa lo pendiente y TERMINA (no se queda corriendo = no cuesta)

Dos consultas sobre la misma entrada:
  naive  -> escribe todo tal cual           (stream/salida_naive/)
  dedup  -> elimina duplicados por pago_id  (stream/salida_dedup/)

Parametros: --BUCKET <bucket>
"""
import sys

from awsglue.context import GlueContext
from awsglue.job import Job
from awsglue.utils import getResolvedOptions
from pyspark.context import SparkContext
from pyspark.sql import functions as F
from pyspark.sql.types import DoubleType, StringType, StructField, StructType, TimestampType

args = getResolvedOptions(sys.argv, ["JOB_NAME", "BUCKET"])
sc = SparkContext()
glueContext = GlueContext(sc)
spark = glueContext.spark_session
job = Job(glueContext)
job.init(args["JOB_NAME"], args)

BASE = f"s3://{args['BUCKET']}/stream"


def log(msg):
    print(f"[dea-lab-stream] {msg}")


# En streaming el esquema es OBLIGATORIO (no se infiere en cada micro-batch)
schema = StructType([
    StructField("pago_id", StringType()),
    StructField("cuenta_id", StringType()),
    StructField("importe", DoubleType()),
    StructField("event_ts", TimestampType()),
])

entrada = (
    spark.readStream.schema(schema)
    .option("maxFilesPerTrigger", 1)          # 1 fichero = 1 micro-batch (para verlo en el log)
    .json(f"{BASE}/entrada/")
)


def escritor(nombre, destino):
    """foreachBatch: recibe cada micro-batch como un DataFrame normal."""
    def _write(df, batch_id):
        n = df.count()
        log(f"{nombre:<5} micro-batch {batch_id}: {n} filas")
        if n:
            df.withColumn("batch_id", F.lit(batch_id)).write.mode("append").parquet(destino)
    return _write


# --- Consulta 1: NAIVE (sin deduplicar) ---
q_naive = (
    entrada.writeStream
    .foreachBatch(escritor("naive", f"{BASE}/salida_naive/"))
    .option("checkpointLocation", f"{BASE}/chk/naive/")
    .trigger(availableNow=True)
    .start()
)
q_naive.awaitTermination()

# --- Consulta 2: DEDUP (idempotente por pago_id) ---
# El watermark limita cuanto tiempo se recuerdan los pago_id vistos (estado acotado).
# El estado se guarda en el checkpoint -> sobrevive a reinicios del job.
dedup = (
    entrada.withWatermark("event_ts", "1 hour")
    .dropDuplicatesWithinWatermark(["pago_id"])
)
q_dedup = (
    dedup.writeStream
    .foreachBatch(escritor("dedup", f"{BASE}/salida_dedup/"))
    .option("checkpointLocation", f"{BASE}/chk/dedup/")
    .trigger(availableNow=True)
    .start()
)
q_dedup.awaitTermination()

# --- Resultado acumulado (lectura batch de lo escrito hasta ahora) ---
for nombre in ["naive", "dedup"]:
    df = spark.read.parquet(f"{BASE}/salida_{nombre}/")
    total = df.count()
    unicos = df.select("pago_id").distinct().count()
    log(f"TOTAL {nombre:<5}: {total} filas, {unicos} pago_id unicos, {total - unicos} duplicados")

job.commit()
