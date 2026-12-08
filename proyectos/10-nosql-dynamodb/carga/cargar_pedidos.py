"""
Proyecto 10 - Carga datos de ejemplo y ejecuta los 3 patrones de acceso.

Uso:  python cargar_pedidos.py --tabla dea-lab-10-tienda
Diseño de tabla única (single-table design):
  PK = CLIENTE#<id>   SK = PERFIL                      -> perfil del cliente
  PK = CLIENTE#<id>   SK = PEDIDO#<fecha>#<pedido_id>  -> pedidos del cliente, ordenados por fecha
  GSI1PK = ESTADO#<estado>  GSI1SK = <fecha>#<pedido_id> -> pedidos por estado y fecha (operaciones)
"""
import argparse
import time
from decimal import Decimal

import boto3
from boto3.dynamodb.conditions import Attr, Key

ESTADOS = ["PENDIENTE", "ENVIADO", "ENTREGADO"]


def items(n_clientes=20, pedidos_por_cliente=5):
    for c in range(1, n_clientes + 1):
        pk = f"CLIENTE#{c:03d}"
        yield {"PK": pk, "SK": "PERFIL", "tipo": "cliente", "nombre": f"Cliente {c}", "ciudad": ["Madrid", "Sevilla", "Bilbao"][c % 3]}
        for p in range(1, pedidos_por_cliente + 1):
            fecha = f"2026-{1 + (c + p) % 12:02d}-{1 + (c * p) % 28:02d}"
            pid = f"P{c:03d}{p:02d}"
            estado = ESTADOS[(c + p) % 3]
            item = {"PK": pk, "SK": f"PEDIDO#{fecha}#{pid}", "tipo": "pedido", "pedido_id": pid, "fecha": fecha,
                    "estado": estado, "importe": Decimal(str(round(10 + (c * 37 + p * 11) % 300 + 0.99, 2))),
                    "GSI1PK": f"ESTADO#{estado}", "GSI1SK": f"{fecha}#{pid}"}
            if estado == "ENTREGADO":
                item["expira"] = int(time.time()) + 120  # TTL: se borra solo (en minutos u horas, no al segundo)
            yield item


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tabla", default="dea-lab-10-tienda")
    ap.add_argument("--region", default="eu-north-1")
    a = ap.parse_args()
    t = boto3.resource("dynamodb", region_name=a.region).Table(a.tabla)

    with t.batch_writer() as w:  # agrupa en BatchWriteItem de 25 y reintenta los no procesados
        for it in items():
            w.put_item(Item=it)

    # Patrón 1: pedidos de un cliente en un rango de fechas -> Query sobre la tabla (sin Scan)
    r1 = t.query(KeyConditionExpression=Key("PK").eq("CLIENTE#007") & Key("SK").between("PEDIDO#2026-01", "PEDIDO#2026-07"),
                 ReturnConsumedCapacity="TOTAL")
    # Patrón 2: perfil -> GetItem (lectura eventual = media RCU)
    r2 = t.get_item(Key={"PK": "CLIENTE#007", "SK": "PERFIL"}, ReturnConsumedCapacity="TOTAL")
    # Patrón 3: pedidos pendientes más recientes -> Query sobre el GSI
    r3 = t.query(IndexName="GSI1", KeyConditionExpression=Key("GSI1PK").eq("ESTADO#PENDIENTE"),
                 ScanIndexForward=False, Limit=5, ReturnConsumedCapacity="TOTAL")
    # Antipatrón: Scan con filtro lee TODA la tabla y cobra todo lo leído, no lo devuelto
    r4 = t.scan(FilterExpression=Attr("GSI1PK").eq("ESTADO#PENDIENTE"), ReturnConsumedCapacity="TOTAL")

    for nombre, r in [("query_cliente", r1), ("get_perfil", r2), ("query_gsi", r3), ("scan_filtro", r4)]:
        n = r.get("Count", 1 if "Item" in r else 0)
        print(f"{nombre:14} items={n:3}  capacidad={r['ConsumedCapacity']['CapacityUnits']}")


if __name__ == "__main__":
    main()
