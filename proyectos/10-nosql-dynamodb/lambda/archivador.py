"""
Proyecto 10 - Archiva el stream de cambios de DynamoDB en el data lake (S3, JSON Lines).

Cada lote del stream se escribe como UN fichero en raw/dynamodb_cdc/fecha=YYYY-MM-DD/.
- TypeDeserializer convierte el formato de DynamoDB ({"S": "x"}, {"N": "3"}) a JSON normal.
- Incluye eventName (INSERT/MODIFY/REMOVE) y las imágenes antigua y nueva: es CDC, como DMS en el proyecto 07.
- Los borrados por TTL llegan como REMOVE con userIdentity.principalId = dynamodb.amazonaws.com.
- Si falla, el event source mapping reintenta el lote; tras agotar reintentos va a la DLQ (SQS).
"""
import json
import os
from datetime import datetime, timezone
from decimal import Decimal

import boto3
from boto3.dynamodb.types import TypeDeserializer

s3 = boto3.client("s3")
des = TypeDeserializer()
BUCKET = os.environ["BUCKET"]


def _plano(imagen):
    return {k: des.deserialize(v) for k, v in (imagen or {}).items()} or None


def _json(o):
    return float(o) if isinstance(o, Decimal) else str(o)


def handler(event, context):
    lineas = []
    for rec in event["Records"]:
        d = rec["dynamodb"]
        lineas.append(json.dumps({
            "evento": rec["eventName"],
            "ts": datetime.fromtimestamp(d["ApproximateCreationDateTime"], timezone.utc).isoformat(),
            "por_ttl": rec.get("userIdentity", {}).get("principalId") == "dynamodb.amazonaws.com",
            "clave": _plano(d["Keys"]),
            "nuevo": _plano(d.get("NewImage")),
            "antiguo": _plano(d.get("OldImage")),
        }, default=_json, ensure_ascii=False))
    hoy = datetime.now(timezone.utc).strftime("%Y-%m-%d")
    clave = f"raw/dynamodb_cdc/fecha={hoy}/{context.aws_request_id}.json"
    s3.put_object(Bucket=BUCKET, Key=clave, Body="\n".join(lineas).encode(), ContentType="application/x-ndjson")
    return {"escritos": len(lineas), "clave": clave}
