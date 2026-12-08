"""
Proyecto 04 - Lambda que valida cada fichero que llega a landing/ y lo enruta.

Disparo: EventBridge (evento "Object Created" de S3, prefijo landing/ventas/).
  - Fichero valido   -> raw/ventas/fecha_carga=YYYY-MM-DD/<nombre>   (y se borra de landing)
  - Fichero invalido -> quarantine/ventas/<nombre> + <nombre>.motivo.json + aviso SNS

Idempotente: si EventBridge reintenta, copiar al mismo destino y borrar un objeto
que ya no existe no produce efectos duplicados.
"""
import csv
import io
import json
import os
from datetime import datetime, timezone

import boto3

s3 = boto3.client("s3")
sns = boto3.client("sns")

COLUMNAS = ["fecha", "producto", "categoria", "cantidad", "precio", "ciudad"]
MAX_BYTES = int(os.environ.get("MAX_BYTES", 50 * 1024 * 1024))
MAX_PCT_ERRONEAS = float(os.environ.get("MAX_PCT_ERRONEAS", 10))
TOPIC_ARN = os.environ["TOPIC_ARN"]


def validar(texto: str) -> list[str]:
    """Devuelve la lista de motivos de rechazo (vacía si el fichero es válido)."""
    filas = list(csv.reader(io.StringIO(texto)))
    if not filas:
        return ["fichero vacío"]
    cabecera = [c.strip().lower() for c in filas[0]]
    if cabecera != COLUMNAS:
        return [f"cabecera {cabecera} distinta de {COLUMNAS}"]
    datos = filas[1:]
    if not datos:
        return ["sin filas de datos"]
    erroneas = 0
    for f in datos:
        try:
            datetime.strptime(f[0], "%Y-%m-%d")
            float(f[4])
            if int(f[3]) <= 0:
                raise ValueError
        except (ValueError, IndexError):
            erroneas += 1
    pct = 100 * erroneas / len(datos)
    if pct > MAX_PCT_ERRONEAS:
        return [f"{erroneas} de {len(datos)} filas erróneas ({pct:.1f} % > {MAX_PCT_ERRONEAS} %)"]
    return []


def handler(event, context):
    bucket = event["detail"]["bucket"]["name"]
    key = event["detail"]["object"]["key"]
    nombre = key.rsplit("/", 1)[-1]
    size = event["detail"]["object"].get("size", 0)

    if size > MAX_BYTES:
        motivos = [f"tamaño {size} B > {MAX_BYTES} B: procesar con Glue, no con Lambda"]
    else:
        try:
            cuerpo = s3.get_object(Bucket=bucket, Key=key)["Body"].read()
        except s3.exceptions.NoSuchKey:
            return {"estado": "ya procesado", "key": key}  # reintento de un evento ya tratado
        try:
            motivos = validar(cuerpo.decode("utf-8"))
        except UnicodeDecodeError:
            motivos = ["no es UTF-8"]

    hoy = datetime.now(timezone.utc).strftime("%Y-%m-%d")
    destino = f"raw/ventas/fecha_carga={hoy}/{nombre}" if not motivos else f"quarantine/ventas/{nombre}"
    s3.copy_object(Bucket=bucket, Key=destino, CopySource={"Bucket": bucket, "Key": key})
    if motivos:
        s3.put_object(Bucket=bucket, Key=f"{destino}.motivo.json",
                      Body=json.dumps({"origen": key, "motivos": motivos}, ensure_ascii=False).encode())
        sns.publish(TopicArn=TOPIC_ARN, Subject=f"Fichero rechazado: {nombre}"[:100],
                    Message=json.dumps({"bucket": bucket, "key": key, "motivos": motivos}, ensure_ascii=False))
    s3.delete_object(Bucket=bucket, Key=key)

    resultado = {"estado": "rechazado" if motivos else "aceptado", "origen": key, "destino": destino, "motivos": motivos}
    print(json.dumps(resultado, ensure_ascii=False))  # queda en CloudWatch Logs
    return resultado
