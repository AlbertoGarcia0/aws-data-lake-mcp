"""
Paso 2 - Rol IAM para Glue, base de datos del Data Catalog y crawler de raw/ventas/.
Uso: python crear_rol_db_crawler.py   (requiere boto3)
"""
import json
import time

import boto3

REGION = "eu-north-1"
account = boto3.client("sts").get_caller_identity()["Account"]
BUCKET = f"dea-lab-{account}-eun1"
ROLE = "dea-lab-glue-role"
DB = "dea_lab"
CRAWLER = "dea-lab-raw-ventas-crawler"
TAGS = {"Project": "dea-lab"}

iam = boto3.client("iam")
glue = boto3.client("glue", region_name=REGION)

# --- Rol de servicio de Glue (con proteccion confused deputy) ---
trust = {
    "Version": "2012-10-17",
    "Statement": [{
        "Effect": "Allow",
        "Principal": {"Service": "glue.amazonaws.com"},
        "Action": "sts:AssumeRole",
        "Condition": {"StringEquals": {"aws:SourceAccount": account}},
    }],
}
iam.create_role(RoleName=ROLE, AssumeRolePolicyDocument=json.dumps(trust),
                Tags=[{"Key": k, "Value": v} for k, v in TAGS.items()])
# Politica gestionada: Data Catalog + CloudWatch Logs + lo basico de Glue
iam.attach_role_policy(RoleName=ROLE, PolicyArn="arn:aws:iam::aws:policy/service-role/AWSGlueServiceRole")
# Acceso S3 limitado a NUESTRO bucket (la gestionada solo cubre buckets aws-glue-*)
s3_policy = {
    "Version": "2012-10-17",
    "Statement": [
        {"Effect": "Allow", "Action": ["s3:ListBucket"], "Resource": f"arn:aws:s3:::{BUCKET}"},
        {"Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
         "Resource": f"arn:aws:s3:::{BUCKET}/*"},
    ],
}
iam.put_role_policy(RoleName=ROLE, PolicyName="dea-lab-s3-access", PolicyDocument=json.dumps(s3_policy))
time.sleep(10)  # propagacion de IAM

# --- Base de datos del Data Catalog ---
glue.create_database(DatabaseInput={"Name": DB, "Description": "Laboratorio DEA - data lake de ventas"})

# --- Crawler bajo demanda (sin Schedule => no se queda corriendo) ---
glue.create_crawler(
    Name=CRAWLER,
    Role=ROLE,
    DatabaseName=DB,
    TablePrefix="raw_",
    Targets={"S3Targets": [{"Path": f"s3://{BUCKET}/raw/ventas/"}]},
    SchemaChangePolicy={"UpdateBehavior": "UPDATE_IN_DATABASE", "DeleteBehavior": "LOG"},
    Tags=TAGS,
)
glue.start_crawler(Name=CRAWLER)
while glue.get_crawler(Name=CRAWLER)["Crawler"]["State"] != "READY":
    time.sleep(15)
print(glue.get_crawler(Name=CRAWLER)["Crawler"]["LastCrawl"])
print(json.dumps(glue.get_table(DatabaseName=DB, Name="raw_ventas")["Table"]["StorageDescriptor"]["Columns"], indent=2))
