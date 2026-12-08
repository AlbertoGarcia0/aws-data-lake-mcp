"""
Paso 5 - Glue Job con AWS Glue Data Quality DENTRO del pipeline (Glue 5.0).

Patron: ESTANDARIZAR -> VALIDAR (DQDL) -> ENRUTAR
  1. Lee raw_ventas del Data Catalog.
  2. Estandariza (tipos, trim, mayusculas) para no rechazar filas "arreglables".
  3. Evalua reglas DQDL fila a fila con EvaluateDataQuality.
  4. Filas que fallan  -> s3://<bucket>/quarantine/ventas/  (con el motivo del fallo)
     Filas que pasan   -> dedupe -> Parquet particionado en processed/ventas_dq/
  5. Si el % de filas malas supera MAX_FAIL_PCT, el job FALLA (no contamina processed).
  Los resultados se publican en CloudWatch y en la consola de Glue (pestana Data quality).

Parametros:
  --DATABASE dea_lab  --SOURCE_TABLE raw_ventas  --TARGET_TABLE processed_ventas_dq
  --TARGET_PATH s3://<bucket>/processed/ventas_dq/
  --QUARANTINE_PATH s3://<bucket>/quarantine/ventas/
  --MAX_FAIL_PCT 10
"""
import sys

from awsglue.context import GlueContext
from awsglue.dynamicframe import DynamicFrame
from awsglue.job import Job
from awsglue.transforms import SelectFromCollection
from awsglue.utils import getResolvedOptions
from awsgluedq.transforms import EvaluateDataQuality
from pyspark.context import SparkContext
from pyspark.sql import functions as F

args = getResolvedOptions(sys.argv, [
    "JOB_NAME", "DATABASE", "SOURCE_TABLE", "TARGET_TABLE",
    "TARGET_PATH", "QUARANTINE_PATH", "MAX_FAIL_PCT",
])

sc = SparkContext()
glueContext = GlueContext(sc)
spark = glueContext.spark_session
job = Job(glueContext)
job.init(args["JOB_NAME"], args)

# ------------------------------------------------------------------
# 1) Leer
# ------------------------------------------------------------------
raw = glueContext.create_dynamic_frame.from_catalog(
    database=args["DATABASE"], table_name=args["SOURCE_TABLE"]
).toDF()

# ------------------------------------------------------------------
# 2) Estandarizar (antes de validar)
#    " hogar " -> "Hogar" no es un dato malo, solo mal formateado.
# ------------------------------------------------------------------
std = (
    raw
    .withColumn("fecha", F.to_date(F.col("fecha").cast("string"), "yyyy-MM-dd"))
    .withColumn("cantidad", F.col("cantidad").cast("int"))
    .withColumn("precio", F.col("precio").cast("double"))
    .withColumn("producto", F.trim("producto"))
    .withColumn("categoria", F.initcap(F.trim("categoria")))
    .withColumn("ciudad", F.initcap(F.trim("ciudad")))
)

# ------------------------------------------------------------------
# 3) Validar con DQDL
#    Reglas de fila (IsComplete, ColumnValues) -> resultado por cada fila.
#    Reglas agregadas (RowCount)              -> solo en el resumen.
# ------------------------------------------------------------------
RULESET = """
Rules = [
    RowCount > 0,
    IsComplete "fecha",
    IsComplete "cantidad",
    IsComplete "precio",
    ColumnValues "cantidad" > 0,
    ColumnValues "precio" > 0,
    ColumnValues "categoria" in ["Electronica", "Hogar", "Deportes", "Libros", "Moda"]
]
"""

dq_results = EvaluateDataQuality().process_rows(
    frame=DynamicFrame.fromDF(std, glueContext, "ventas_std"),
    ruleset=RULESET,
    publishing_options={
        "dataQualityEvaluationContext": "ventas_etl_dq",    # nombre visible en la consola
        "enableDataQualityCloudWatchMetrics": True,         # metricas -> alarmas
        "enableDataQualityResultsPublishing": True,         # historico en Glue
    },
    additional_options={"performanceTuning.caching": "CACHE_NOTHING"},
)

rule_outcomes = SelectFromCollection.apply(dfc=dq_results, key="ruleOutcomes").toDF()
rows = SelectFromCollection.apply(dfc=dq_results, key="rowLevelOutcomes").toDF()

print("[dea-lab-dq] Resultado por regla:")
for r in rule_outcomes.select("Rule", "Outcome", "FailureReason").collect():
    print(f"[dea-lab-dq]   {r['Outcome']:<7} {r['Rule']}  {r['FailureReason'] or ''}")

# ------------------------------------------------------------------
# 4) Enrutar: cuarentena vs. datos buenos
#    Columnas que anade EvaluateDataQuality a cada fila:
#      DataQualityEvaluationResult ("Passed"/"Failed"),
#      DataQualityRulesPass / DataQualityRulesFail / DataQualityRulesSkip (arrays)
# ------------------------------------------------------------------
DQ_COLS = ["DataQualityEvaluationResult", "DataQualityRulesPass",
           "DataQualityRulesFail", "DataQualityRulesSkip"]

total = rows.count()
bad = rows.filter(F.col("DataQualityEvaluationResult") == "Failed")
n_bad = bad.count()
fail_pct = 100.0 * n_bad / total if total else 100.0
print(f"[dea-lab-dq] filas={total} cuarentena={n_bad} ({fail_pct:.1f}%) umbral={args['MAX_FAIL_PCT']}%")

# Cuarentena: guardamos la fila original + que reglas ha fallado + cuando
(bad
 .select(*[c for c in std.columns], F.col("DataQualityRulesFail").alias("reglas_falladas"))
 .withColumn("fecha_cuarentena", F.current_timestamp())
 .coalesce(1)
 .write.mode("overwrite").parquet(args["QUARANTINE_PATH"]))

# Circuit breaker: si hay demasiada basura, paramos ANTES de escribir processed
if fail_pct > float(args["MAX_FAIL_PCT"]):
    raise Exception(f"Calidad insuficiente: {fail_pct:.1f}% de filas invalidas "
                    f"(> {args['MAX_FAIL_PCT']}%). Revisa {args['QUARANTINE_PATH']}")

good = (
    rows.filter(F.col("DataQualityEvaluationResult") == "Passed")
    .drop(*DQ_COLS)
    .dropDuplicates()                       # los duplicados no son "invalidos" por fila
    .withColumn("importe", F.round(F.col("cantidad") * F.col("precio"), 2))
    .withColumn("anio", F.year("fecha"))
    .withColumn("mes", F.month("fecha"))
)
print(f"[dea-lab-dq] filas buenas tras dedupe={good.count()}")

# ------------------------------------------------------------------
# 5) Escribir processed + actualizar Data Catalog (igual que el job del paso 4)
# ------------------------------------------------------------------
glueContext.purge_s3_path(args["TARGET_PATH"], {"retentionPeriod": 0})
sink = glueContext.getSink(
    connection_type="s3", path=args["TARGET_PATH"],
    enableUpdateCatalog=True, updateBehavior="UPDATE_IN_DATABASE",
    partitionKeys=["anio", "mes"],
)
sink.setFormat("glueparquet", compression="snappy")
sink.setCatalogInfo(catalogDatabase=args["DATABASE"], catalogTableName=args["TARGET_TABLE"])
sink.writeFrame(DynamicFrame.fromDF(good.coalesce(1), glueContext, "ventas_dq"))

job.commit()
