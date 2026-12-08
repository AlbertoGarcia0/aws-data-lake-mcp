"""
Proyecto 06 - Productor de pagos simulados hacia Kinesis Data Streams.

Uso:  python productor.py --stream dea-lab-06-pagos --segundos 60 --por-segundo 20
- Clave de partición = cliente_id: todos los pagos de un cliente van al mismo shard
  y llegan EN ORDEN (Kinesis garantiza el orden por clave, no global).
- Cada lote PutRecords admite hasta 500 registros; se reintentan solo los que fallan
  (FailedRecordCount > 0, normalmente ProvisionedThroughputExceededException).
- El 2 % de los pagos se reenvía (simula reintentos del productor) para practicar
  la deduplicación aguas abajo (at-least-once).
"""
import argparse
import json
import random
import time
import uuid
from datetime import datetime, timezone

import boto3


def pago():
    return {
        "pago_id": str(uuid.uuid4()),
        "cliente_id": f"C{random.randint(1, 200):04d}",
        "importe": round(random.lognormvariate(3.5, 1.0), 2),  # cola larga: algunos pagos altos
        "moneda": "EUR",
        "canal": random.choice(["web", "app", "tpv"]),
        "ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
    }


def enviar(kinesis, stream, registros):
    pendientes = registros
    for intento in range(5):
        r = kinesis.put_records(StreamName=stream, Records=pendientes)
        if r["FailedRecordCount"] == 0:
            return
        pendientes = [rec for rec, res in zip(pendientes, r["Records"]) if "ErrorCode" in res]
        time.sleep(0.1 * 2 ** intento)  # backoff exponencial
    raise RuntimeError(f"{len(pendientes)} registros sin enviar tras 5 intentos")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--stream", default="dea-lab-06-pagos")
    ap.add_argument("--region", default="eu-north-1")
    ap.add_argument("--segundos", type=int, default=60)
    ap.add_argument("--por-segundo", type=int, default=20)
    a = ap.parse_args()
    kinesis = boto3.client("kinesis", region_name=a.region)
    total = 0
    fin = time.time() + a.segundos
    while time.time() < fin:
        lote = [pago() for _ in range(a.por_segundo)]
        lote += random.sample(lote, max(1, a.por_segundo // 50))  # ~2 % duplicados
        enviar(kinesis, a.stream, [{"Data": json.dumps(p).encode(), "PartitionKey": p["cliente_id"]} for p in lote])
        total += len(lote)
        time.sleep(1)
    print(f"Enviados {total} registros a {a.stream}")


if __name__ == "__main__":
    main()
