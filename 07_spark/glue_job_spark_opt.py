"""
Paso 7a - Optimizacion de Spark (Glue 5.0 / Spark 3.5) con planes de ejecucion reales.

Demos:
  1. Poda de particiones y de columnas (partition pruning / column pruning)
  2. Broadcast join vs Sort-Merge join (shuffle)
  3. Data skew y salting
  4. repartition vs coalesce

Busca en el log las lineas [dea-lab-spark].
Parametros: --DATABASE dea_lab   (+ --enable-glue-datacatalog true para usar spark.table)
"""
import sys
import time

from awsglue.context import GlueContext
from awsglue.job import Job
from awsglue.utils import getResolvedOptions
from pyspark.context import SparkContext
from pyspark.sql import functions as F

args = getResolvedOptions(sys.argv, ["JOB_NAME", "DATABASE"])
sc = SparkContext()
glueContext = GlueContext(sc)
spark = glueContext.spark_session
job = Job(glueContext)
job.init(args["JOB_NAME"], args)
DB = args["DATABASE"]


def log(msg):
    print(f"[dea-lab-spark] {msg}")


def plan(df, title):
    """Imprime el plan fisico (lo mismo que df.explain()) con prefijo para filtrarlo."""
    log(f"===== PLAN: {title} =====")
    for line in df._jdf.queryExecution().executedPlan().toString().splitlines():
        log("   " + line[:400])


def timed(label, df):
    t = time.time()
    n = df.count()
    log(f"{label}: {n} filas en {time.time() - t:.1f} s")


log(f"Spark {spark.version} | AQE={spark.conf.get('spark.sql.adaptive.enabled')} | "
    f"shuffle.partitions={spark.conf.get('spark.sql.shuffle.partitions')} | "
    f"autoBroadcastJoinThreshold={spark.conf.get('spark.sql.autoBroadcastJoinThreshold')}")

# ======================================================================
# 1) PODA DE PARTICIONES Y COLUMNAS sobre processed_ventas (anio/mes)
# ======================================================================
ventas = spark.table(f"{DB}.processed_ventas")

# a) Filtro por las columnas de particion -> solo lee la carpeta anio=2026/mes=3
q_part = ventas.filter((F.col("anio") == 2026) & (F.col("mes") == 3)).select("categoria", "importe")
plan(q_part, "1a filtro por anio/mes -> mira PartitionFilters y ReadSchema")

# b) Mismo filtro pero por 'fecha' (NO es columna de particion) -> lee TODAS las particiones
q_fecha = ventas.filter(F.col("fecha") >= F.lit("2026-03-01").cast("date")).select("categoria", "importe")
plan(q_fecha, "1b filtro por fecha -> PartitionFilters vacio, solo PushedFilters (estadisticas min/max)")

# ======================================================================
# Datos sinteticos grandes y SESGADOS: 3M filas, 80% en Madrid
# ======================================================================
CIUDADES = ["Madrid", "Barcelona", "Valencia", "Sevilla", "Bilbao", "Malaga", "Zaragoza"]
otras = F.array(*[F.lit(c) for c in CIUDADES[1:]])
big = (
    spark.range(3_000_000)
    .withColumn("r", F.rand(42))
    .withColumn("ciudad", F.when(F.col("r") < 0.8, F.lit("Madrid"))
                .otherwise(F.element_at(otras, (F.floor(F.rand(7) * 6) + 1).cast("int"))))
    .withColumn("importe", F.round(F.rand(1) * 100, 2))
    .drop("r")
    .cache()
)
timed("Tabla de hechos sintetica (cache)", big)

dim = spark.createDataFrame(
    [("Madrid", "Centro"), ("Barcelona", "Este"), ("Valencia", "Este"), ("Sevilla", "Sur"),
     ("Bilbao", "Norte"), ("Malaga", "Sur"), ("Zaragoza", "Norte")],
    ["ciudad", "region"],
)

# ======================================================================
# 2) BROADCAST JOIN vs SORT-MERGE JOIN
# ======================================================================
# a) Por defecto. RESULTADO REAL: el plan inicial es SortMergeJoin, NO broadcast.
#    'dim' viene de una lista local (Scan ExistingRDD) -> Spark NO tiene estadisticas
#    de su tamano y no puede saber que es < 10 MB. Solo AQE podria cambiarlo en
#    ejecucion con estadisticas reales. Leccion: si sabes que una tabla es pequena,
#    usa el hint F.broadcast() (2c) en lugar de confiar en el umbral automatico.
j_auto = big.join(dim, "ciudad").groupBy("region").agg(F.sum("importe").alias("importe"))
plan(j_auto, "2a join automatico -> dim sin estadisticas: plan inicial SortMergeJoin")
timed("2a Broadcast automatico", j_auto)

# b) Desactivamos el broadcast -> Sort-Merge Join: SHUFFLE de las dos tablas
spark.conf.set("spark.sql.autoBroadcastJoinThreshold", "-1")
j_smj = big.join(dim, "ciudad").groupBy("region").agg(F.sum("importe").alias("importe"))
plan(j_smj, "2b broadcast desactivado -> SortMergeJoin + Exchange hashpartitioning en ambos lados")
timed("2b Sort-Merge Join", j_smj)

# c) Hint explicito: fuerza broadcast aunque el umbral este desactivado
j_hint = big.join(F.broadcast(dim), "ciudad").groupBy("region").agg(F.sum("importe").alias("importe"))
plan(j_hint, "2c hint F.broadcast(dim) -> BroadcastHashJoin otra vez")
timed("2c Broadcast con hint", j_hint)
spark.conf.set("spark.sql.autoBroadcastJoinThreshold", "10485760")

# ======================================================================
# 3) DATA SKEW y SALTING
#    Repartimos por 'ciudad' en 8 particiones: una se lleva el 80% (Madrid)
#    -> en un join/agregacion real, esa tarea tarda 4x mas y el resto espera.
# ======================================================================
def filas_por_particion(df, titulo):
    filas = (df.groupBy(F.spark_partition_id().alias("p")).count()
             .orderBy("p").collect())
    total = sum(r["count"] for r in filas)
    log(f"--- {titulo} ---")
    for r in filas:
        log(f"   particion {r['p']}: {r['count']:>9} filas ({100 * r['count'] / total:5.1f}%) "
            + "#" * int(40 * r["count"] / total))


filas_por_particion(big.repartition(8, "ciudad"), "3a repartition(8, ciudad): SKEW")

# Salting: anadimos un numero aleatorio 0..7 a la clave -> Madrid se reparte en 8 trozos
salted = big.withColumn("salt", (F.rand(3) * 8).cast("int")).repartition(8, "ciudad", "salt")
filas_por_particion(salted, "3b repartition(8, ciudad, salt): SALTING")

# Agregacion en dos fases con salt: primero por (ciudad, salt), luego por ciudad
dos_fases = (salted.groupBy("ciudad", "salt").agg(F.sum("importe").alias("parcial"))
             .groupBy("ciudad").agg(F.round(F.sum("parcial"), 2).alias("importe")))
for r in dos_fases.orderBy("ciudad").collect():
    log(f"   {r['ciudad']:<10} {r['importe']}")

# ======================================================================
# 4) REPARTITION vs COALESCE
# ======================================================================
log(f"Particiones de 'big' ahora: {big.rdd.getNumPartitions()}")
plan(big.repartition(4), "4a repartition(4) -> Exchange RoundRobinPartitioning (SHUFFLE completo)")
plan(big.coalesce(1), "4b coalesce(1) -> Coalesce (sin shuffle, junta particiones)")

big.unpersist()
job.commit()
