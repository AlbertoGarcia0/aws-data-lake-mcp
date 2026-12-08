"""
Proyecto 06 - Consumidor en tiempo real (Lambda + event source mapping de Kinesis).

Detecta pagos sospechosos (importe > UMBRAL) y publica un aviso en SNS.
- ReportBatchItemFailures: si un registro falla, solo se reintenta desde ese registro,
  no el lote entero (evita reprocesar y bloquear el shard).
- El archivado a S3 NO lo hace esta Lambda: lo hace Firehose en paralelo
  (dos consumidores independientes del mismo stream).
"""
import base64
import json
import os

import boto3

sns = boto3.client("sns")
UMBRAL = float(os.environ.get("UMBRAL", 500))
TOPIC_ARN = os.environ["TOPIC_ARN"]


def handler(event, context):
    fallos = []
    alertas = []
    for rec in event["Records"]:
        seq = rec["kinesis"]["sequenceNumber"]
        try:
            pago = json.loads(base64.b64decode(rec["kinesis"]["data"]))
            if pago["importe"] > UMBRAL:
                alertas.append({k: pago[k] for k in ("pago_id", "cliente_id", "importe", "canal", "ts")})
        except (ValueError, KeyError):
            fallos.append({"itemIdentifier": seq})
            break  # en Kinesis el orden importa: se reintenta desde el primer fallo
    if alertas:
        sns.publish(TopicArn=TOPIC_ARN, Subject=f"{len(alertas)} pagos sospechosos",
                    Message=json.dumps(alertas, ensure_ascii=False)[:250000])
    return {"batchItemFailures": fallos}
