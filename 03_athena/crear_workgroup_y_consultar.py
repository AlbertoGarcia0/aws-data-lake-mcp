"""
Paso 3 - Workgroup de Athena con control de coste y ejecucion de consultas de un .sql.
Uso: python crear_workgroup_y_consultar.py consultas_raw.sql   (requiere boto3)
"""
import sys
import time

import boto3

REGION = "eu-north-1"
account = boto3.client("sts").get_caller_identity()["Account"]
BUCKET = f"dea-lab-{account}-eun1"
WG = "dea-lab"
athena = boto3.client("athena", region_name=REGION)

try:
    athena.create_work_group(
        Name=WG,
        Configuration={
            "ResultConfiguration": {
                "OutputLocation": f"s3://{BUCKET}/athena-results/",
                "EncryptionConfiguration": {"EncryptionOption": "SSE_S3"},
            },
            "EnforceWorkGroupConfiguration": True,           # nadie puede cambiar la salida
            "BytesScannedCutoffPerQuery": 100 * 1024 * 1024,  # cancela consultas > 100 MB
            "PublishCloudWatchMetricsEnabled": False,
            "EngineVersion": {"SelectedEngineVersion": "AUTO"},
        },
        Tags=[{"Key": "Project", "Value": "dea-lab"}],
    )
except athena.exceptions.InvalidRequestException:
    pass  # ya existe

sql_file = sys.argv[1] if len(sys.argv) > 1 else "consultas_raw.sql"
sql = "\n".join(l for l in open(sql_file, encoding="utf-8") if not l.strip().startswith("--"))
for q in [s.strip() for s in sql.split(";") if s.strip()]:
    qid = athena.start_query_execution(QueryString=q, WorkGroup=WG,
                                       QueryExecutionContext={"Database": "dea_lab"})["QueryExecutionId"]
    while True:
        e = athena.get_query_execution(QueryExecutionId=qid)["QueryExecution"]
        if e["Status"]["State"] in ("SUCCEEDED", "FAILED", "CANCELLED"):
            break
        time.sleep(1)
    print(f"\n{q.splitlines()[0][:70]}...  -> {e['Status']['State']}, "
          f"escaneado={e['Statistics'].get('DataScannedInBytes')} bytes")
    if e["Status"]["State"] == "SUCCEEDED":
        for row in athena.get_query_results(QueryExecutionId=qid)["ResultSet"]["Rows"][:20]:
            print("  ", [c.get("VarCharValue") for c in row["Data"]])
