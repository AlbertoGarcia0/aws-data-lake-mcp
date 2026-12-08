# 04 · Ingesta por eventos: S3 → EventBridge → Lambda

> **Estado:** ✅ validado en AWS el 8-dic-2026 (Terraform + prueba vía AWS MCP) · **Coste:** ≈ 0 (capa gratuita de Lambda, EventBridge, SNS y SQS) · **IaC:** Terraform

## El problema

Varios sistemas dejan ficheros CSV en un bucket a cualquier hora. Hoy un proceso nocturno los recoge, y si un fichero viene mal (otra cabecera, fechas inválidas, separador distinto) se descubre al día siguiente, cuando el ETL ya ha fallado. Se quiere validar **cada fichero en el momento en que llega**, separar lo bueno de lo malo, avisar a quien lo envió y no perder nunca un fichero aunque algo falle.

## Herramientas y opciones

| Decisión | Opciones | Cuándo elegir cada una |
|---|---|---|
| Cómo enterarse de que llega un fichero | Notificaciones de S3 (directas a Lambda, SQS o SNS), **S3 → EventBridge**, sondeo programado | Notificación directa: el más simple, un destino por prefijo y sufijo. **EventBridge**: filtros ricos, varios destinos, reintentos, DLQ, archivo y *replay*. Sondeo: solo si el origen no emite eventos |
| Quién procesa | **Lambda**, Glue Python Shell, Glue Spark, Fargate | Lambda para ficheros pequeños (< 15 min, < 10 GB de memoria). Glue o Fargate para ficheros grandes (ver el [proyecto 05](../05-orquestacion-step-functions/)) |
| Desacoplar o amortiguar | Invocación directa, cola SQS intermedia | SQS si llegan miles de ficheros a la vez y hay que limitar la concurrencia hacia el destino |
| Qué hacer con los fallos | Reintentos + **DLQ (SQS)**, destinos *on-failure* de Lambda | DLQ en el *target* de EventBridge: recoge los eventos que no se pudieron entregar o procesar |
| Avisar | **SNS** (email, SMS, HTTP), EventBridge → Slack o Chatbot | SNS es lo más directo; se pueden añadir suscriptores sin tocar la Lambda |

## Qué se usa y por qué

- **S3 → EventBridge:** se pueden añadir consumidores más tarde (por ejemplo, auditoría o un catálogo) sin tocar el bucket. También da reintentos (2) y una DLQ sin escribir código.
- **Lambda Python en arm64 (Graviton):** el fichero cabe en memoria, la validación dura milisegundos y Graviton es ~20 % más barato. Con tráfico a ráfagas y en reposo la mayor parte del tiempo, el modo On-Demand escala a cero.
- **Zonas `landing/ → raw/ | quarantine/`:** el fichero solo entra en `raw/` si es válido. En `quarantine/` se guarda con un `.motivo.json` legible, y **un fichero nunca se pierde**.
- **Idempotencia:** si EventBridge reintenta, la copia va al mismo destino y un objeto ya borrado devuelve `NoSuchKey`, que se trata como "ya procesado".
- **Mínimo privilegio:** la Lambda solo puede leer y borrar en `landing/*`, escribir en `raw/*` y `quarantine/*` y publicar en un único topic.
- **Barreras de coste y seguridad:** lifecycle (landing caduca a los 7 días y cuarentena a los 30), política que deniega el acceso sin TLS, bucket privado y cifrado, y logs con 7 días de retención.

## Arquitectura

```
 productor ──PUT──► s3://dea-lab-04-…/landing/ventas/x.csv
                         │ (EventBridge activado en el bucket)
                         ▼
                 EventBridge rule  "Object Created" + prefijo landing/ventas/
                         │  reintentos: 2 · edad máx.: 1 h
                         ├──────────────► SQS DLQ  (si falla todo) ──► alarma ──► SNS
                         ▼
                 Lambda validador (python3.13, arm64, 256 MB)
                    ├─ válido   ──► raw/ventas/fecha_carga=YYYY-MM-DD/x.csv
                    └─ inválido ──► quarantine/ventas/x.csv + x.csv.motivo.json ──► SNS (email)
                    (borra el original de landing/)
                 Alarma: Errors > 0 ──► SNS
```

## Solución

| Fichero | Qué contiene |
|---|---|
| [lambda/validador.py](lambda/validador.py) | Validación (cabecera, fecha, cantidad > 0, precio numérico, % máximo de filas erróneas) y enrutado |
| [terraform/main.tf](terraform/main.tf) | Bucket seguro con lifecycle, regla de EventBridge, Lambda, rol IAM, SNS, DLQ y 2 alarmas (18 recursos) |
| [terraform/variables.tf](terraform/variables.tf) | Región, prefijo, email de alertas y umbral de filas erróneas |
| [datos/](datos/) | Tres ficheros de prueba: uno válido, uno con otra cabecera y uno con el 75 % de filas erróneas |

```powershell
cd terraform
copy terraform.tfvars.example terraform.tfvars   # pon tu email (confirma la suscripción que llega)
terraform init
terraform apply
aws s3 cp ..\datos\ventas_ok.csv s3://<bucket>/landing/ventas/
```

## Resultados (validación del 8-dic-2026)

| Medida | Valor |
|---|---|
| `terraform apply` (18 recursos) | 62 s |
| Desde la subida de los 3 ficheros hasta que todos están enrutados | **3,2 s** |
| Duración de la Lambda | 221-608 ms (*cold start* de 300-390 ms en las dos primeras) |
| Memoria máxima usada | 95-96 MB de 256 MB: se podría bajar a 128 MB |
| Avisos SNS publicados | 2 (uno por cada fichero rechazado) |
| Mensajes en la DLQ | 0 |
| `terraform destroy` | 76 s |

Motivos de rechazo que escribió la Lambda:
- `ventas_cabecera_mal.csv`: `cabecera ['fecha;producto;importe'] distinta de ['fecha', 'producto', 'categoria', 'cantidad', 'precio', 'ciudad']`
- `ventas_filas_mal.csv`: `3 de 4 filas erróneas (75.0 % > 10.0 %)`

## Ejercicios propuestos

1. Ficheros > 50 MB: en lugar de rechazarlos, que arranquen el Step Functions del [proyecto 05](../05-orquestacion-step-functions/) (otro *target* de la misma regla, con un filtro `numeric` por `size`).
2. Cambia la invocación directa por una cola SQS con `MaximumConcurrency` y prueba a subir 500 ficheros a la vez.
3. Activa el archivo de EventBridge y reproduce (*replay*) los eventos de la última hora tras corregir un bug de la Lambda.

## Conceptos DEA-C01

- Patrones de ingesta por eventos frente a programada; fan-out con EventBridge.
- Invocación asíncrona de Lambda: reintentos, DLQ, *destinations*, idempotencia.
- Límites de Lambda (15 min, 10 GB de memoria, 10 GB de `/tmp`) y cuándo pasar a Glue o Fargate.
- Lifecycle de S3, cifrado por defecto, `aws:SecureTransport`.

## Limpieza

```powershell
terraform destroy   # el bucket tiene force_destroy = true: borra también los objetos
```
