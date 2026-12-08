"""
Paso 4 - Glue Job (PySpark, Glue 5.0)
raw_ventas (CSV) -> limpieza -> Parquet (Snappy) particionado por anio/mes en processed/ventas/
y registro/actualizacion de la tabla processed_ventas en el Data Catalog desde el propio job
(enableUpdateCatalog), sin necesidad de un segundo crawler.

Parametros del job:
  --DATABASE      dea_lab
  --SOURCE_TABLE  raw_ventas
  --TARGET_TABLE  processed_ventas
  --TARGET_PATH   s3://<bucket>/processed/ventas/
"""
import sys

from awsglue.context import GlueContext
from awsglue.dynamicframe import DynamicFrame
from awsglue.job import Job
from awsglue.utils import getResolvedOptions
from pyspark.context import SparkContext
from pyspark.sql import functions as F

args = getResolvedOptions(sys.argv, ["JOB_NAME", "DATABASE", "SOURCE_TABLE", "TARGET_TABLE", "TARGET_PATH"])

sc = SparkContext()
glueContext = GlueContext(sc)
spark = glueContext.spark_session
job = Job(glueContext)
job.init(args["JOB_NAME"], args)

# 1) Leer desde el Data Catalog (el crawler definio esquema y ubicacion)
raw = glueContext.create_dynamic_frame.from_catalog(
    database=args["DATABASE"], table_name=args["SOURCE_TABLE"]
).toDF()
filas_in = raw.count()

# 2) Limpieza
df = (
    raw
    # tipos explicitos: no depender de lo que infiera el crawler
    .withColumn("fecha", F.to_date(F.col("fecha").cast("string"), "yyyy-MM-dd"))
    .withColumn("cantidad", F.col("cantidad").cast("int"))
    .withColumn("precio", F.col("precio").cast("double"))
    # normalizar texto: espacios y mayusculas/minusculas
    .withColumn("producto", F.trim(F.col("producto")))
    .withColumn("categoria", F.initcap(F.trim(F.col("categoria"))))
    .withColumn("ciudad", F.initcap(F.trim(F.col("ciudad"))))
    # reglas de calidad: sin nulos y valores positivos
    .filter(F.col("fecha").isNotNull())
    .filter(F.col("cantidad").isNotNull() & (F.col("cantidad") > 0))
    .filter(F.col("precio").isNotNull() & (F.col("precio") > 0))
    # duplicados exactos
    .dropDuplicates()
    # columnas derivadas
    .withColumn("importe", F.round(F.col("cantidad") * F.col("precio"), 2))
    .withColumn("anio", F.year("fecha"))
    .withColumn("mes", F.month("fecha"))
)
filas_out = df.count()
print(f"[dea-lab] filas leidas={filas_in} filas escritas={filas_out} descartadas={filas_in - filas_out}")

# 3) Idempotencia: vaciar el destino antes de reescribir (retentionPeriod=0 => borra todo)
glueContext.purge_s3_path(args["TARGET_PATH"], {"retentionPeriod": 0})

# 4) Escribir Parquet particionado y actualizar el Data Catalog
sink = glueContext.getSink(
    connection_type="s3",
    path=args["TARGET_PATH"],
    enableUpdateCatalog=True,
    updateBehavior="UPDATE_IN_DATABASE",
    partitionKeys=["anio", "mes"],
)
sink.setFormat("glueparquet", compression="snappy")
sink.setCatalogInfo(catalogDatabase=args["DATABASE"], catalogTableName=args["TARGET_TABLE"])
sink.writeFrame(DynamicFrame.fromDF(df.coalesce(1), glueContext, "ventas_limpias"))

job.commit()
