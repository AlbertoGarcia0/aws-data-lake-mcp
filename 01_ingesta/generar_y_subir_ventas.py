"""
Paso 1 - Genera un CSV de ventas (~1.000 filas + suciedad intencionada),
crea el bucket del laboratorio y sube el fichero a raw/ventas/.

Requiere: boto3 y credenciales de AWS (región eu-north-1).
Uso local:  python generar_y_subir_ventas.py
(En el laboratorio se ejecutó desde el AWS MCP server con el mismo código.)
"""
import csv
import io
from datetime import date, timedelta

import boto3
from botocore.exceptions import ClientError

REGION = "eu-north-1"
TAGS = [{"Key": "Project", "Value": "dea-lab"}]

account = boto3.client("sts").get_caller_identity()["Account"]
BUCKET = f"dea-lab-{account}-eun1"
KEY = "raw/ventas/ventas.csv"

# ---------- 1. Generar datos ----------
class LCG:
    """PRNG determinista minimo (el sandbox del MCP no permite 'import random')."""
    def __init__(self, seed): self.s = seed
    def random(self):
        self.s = (1103515245 * self.s + 12345) % 2**31
        return self.s / 2**31
    def randint(self, a, b): return a + int(self.random() * (b - a + 1))
    def uniform(self, a, b): return a + (b - a) * self.random()
    def choice(self, seq): return seq[self.randint(0, len(seq) - 1)]
    def shuffle(self, x):
        for i in range(len(x) - 1, 0, -1):
            j = self.randint(0, i); x[i], x[j] = x[j], x[i]
    def sample(self, seq, k):
        idx = list(range(len(seq))); self.shuffle(idx)
        return [seq[i] for i in idx[:k]]

random = LCG(42)
CATALOGO = {
    "Electronica": [("Portatil", 899.0), ("Auriculares", 59.9), ("Monitor", 189.0), ("Teclado", 45.5), ("Raton", 19.9)],
    "Hogar": [("Cafetera", 79.0), ("Aspiradora", 149.0), ("Lampara", 29.9), ("Sarten", 24.5)],
    "Deportes": [("Zapatillas", 89.9), ("Balon", 21.0), ("Esterilla", 18.5), ("Bicicleta", 459.0)],
    "Libros": [("Novela", 18.9), ("Comic", 12.5), ("Guia AWS", 39.9)],
    "Moda": [("Camiseta", 15.9), ("Vaqueros", 49.9), ("Chaqueta", 99.0)],
}
CIUDADES = ["Madrid", "Barcelona", "Valencia", "Sevilla", "Bilbao", "Malaga", "Zaragoza"]
INICIO, FIN = date(2025, 1, 1), date(2026, 6, 30)
dias = (FIN - INICIO).days

filas = []
for _ in range(960):
    cat = random.choice(list(CATALOGO))
    prod, precio_base = random.choice(CATALOGO[cat])
    f = INICIO + timedelta(days=random.randint(0, dias))
    precio = round(precio_base * random.uniform(0.9, 1.1), 2)
    filas.append([f.isoformat(), prod, cat, random.randint(1, 5), precio, random.choice(CIUDADES)])

# Suciedad intencionada (para que la limpieza del paso 4 tenga trabajo)
filas += [list(x) for x in random.sample(filas, 20)]   # 20 duplicados exactos
for i in random.sample(range(len(filas)), 10):
    filas[i][3] = ""                                   # 10 cantidades nulas
for i in random.sample(range(len(filas)), 5):
    filas[i][3] = -abs(int(filas[i][3] or 1))          # 5 cantidades negativas
for i in random.sample(range(len(filas)), 15):
    filas[i][2] = f"  {filas[i][2].lower()} "          # 15 categorias con espacios/minusculas
for i in random.sample(range(len(filas)), 5):
    filas[i][4] = ""                                   # 5 precios nulos
random.shuffle(filas)

buf = io.StringIO()
w = csv.writer(buf, lineterminator="\n")
w.writerow(["fecha", "producto", "categoria", "cantidad", "precio", "ciudad"])
w.writerows(filas)
body = buf.getvalue().encode("utf-8")

# ---------- 2. Crear bucket seguro ----------
s3 = boto3.client("s3", region_name=REGION)
try:
    s3.create_bucket(Bucket=BUCKET, CreateBucketConfiguration={"LocationConstraint": REGION})
except ClientError as e:
    if e.response["Error"]["Code"] != "BucketAlreadyOwnedByYou":
        raise
s3.put_public_access_block(Bucket=BUCKET, PublicAccessBlockConfiguration={
    "BlockPublicAcls": True, "IgnorePublicAcls": True, "BlockPublicPolicy": True, "RestrictPublicBuckets": True})
s3.put_bucket_encryption(Bucket=BUCKET, ServerSideEncryptionConfiguration={
    "Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]})
s3.put_bucket_tagging(Bucket=BUCKET, Tagging={"TagSet": TAGS})

# ---------- 3. Subir CSV ----------
s3.put_object(Bucket=BUCKET, Key=KEY, Body=body, ContentType="text/csv")
print(f"Subidas {len(filas)} filas ({len(body)} bytes) a s3://{BUCKET}/{KEY}")
