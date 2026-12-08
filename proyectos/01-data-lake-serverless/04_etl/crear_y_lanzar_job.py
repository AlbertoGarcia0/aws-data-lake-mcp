"""
Paso 4 - Sube el script, crea el Glue Job (coste minimo) y lo ejecuta.
Uso: python crear_y_lanzar_job.py   (requiere boto3)
"""
import time

import boto3

REGION = "eu-north-1"
account = boto3.client("sts").get_caller_identity()["Account"]
BUCKET = f"dea-lab-{account}-eun1"
JOB = "dea-lab-ventas-raw-to-parquet"

s3 = boto3.client("s3", region_name=REGION)
glue = boto3.client("glue", region_name=REGION)

s3.upload_file("glue_job_ventas.py", BUCKET, "scripts/glue_job_ventas.py")

glue.create_job(
    Name=JOB,
    Role="dea-lab-glue-role",
    Command={"Name": "glueetl", "ScriptLocation": f"s3://{BUCKET}/scripts/glue_job_ventas.py", "PythonVersion": "3"},
    DefaultArguments={
        "--DATABASE": "dea_lab",
        "--SOURCE_TABLE": "raw_ventas",
        "--TARGET_TABLE": "processed_ventas",
        "--TARGET_PATH": f"s3://{BUCKET}/processed/ventas/",
        "--job-bookmark-option": "job-bookmark-disable",   # carga completa, no incremental
        "--TempDir": f"s3://{BUCKET}/glue-temp/",
        "--enable-metrics": "false",
        "--job-language": "python",
    },
    GlueVersion="5.0",
    WorkerType="G.1X",        # 1 DPU por worker (el mas pequeno para Spark)
    NumberOfWorkers=2,        # minimo permitido para glueetl
    ExecutionClass="FLEX",    # ~35% mas barato que STANDARD; arranque no garantizado
    Timeout=10,               # minutos: corta el job si se cuelga
    MaxRetries=0,             # no pagar reintentos automaticos
    Tags={"Project": "dea-lab"},
)

run_id = glue.start_job_run(JobName=JOB)["JobRunId"]
while True:
    run = glue.get_job_run(JobName=JOB, RunId=run_id)["JobRun"]
    if run["JobRunState"] in ("SUCCEEDED", "FAILED", "TIMEOUT", "STOPPED", "ERROR"):
        break
    time.sleep(20)
print(run["JobRunState"], "segundos:", run.get("ExecutionTime"), "DPU-s:", run.get("DPUSeconds"), run.get("ErrorMessage", ""))
