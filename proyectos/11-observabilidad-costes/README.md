# 11 · Observabilidad y costes de una plataforma de datos

> **Estado:** ✅ validado en AWS el 8-dic-2026 · **Coste:** ≈ 0 (1 dashboard y 2 presupuestos son gratis, Cost Anomaly Detection es gratis y EventBridge y SNS quedan en la capa gratuita; cada llamada a la API de Cost Explorer cuesta 0,01 USD) · **IaC:** Terraform

## El problema

Los proyectos anteriores tienen alarmas sueltas: una DLQ aquí, un `ExecutionsFailed` allá. Pero nadie se entera si un job de Glue falla un domingo, si una consulta de Athena empieza a fallar o si la factura se dispara porque alguien dejó algo encendido. Hace falta un **punto único** de alertas, un **dashboard** común para todos los pipelines y **frenos de coste** que avisen **antes** de gastar.

## Herramientas y opciones

| Necesidad | Opciones en AWS | Cuándo elegir cada una |
|---|---|---|
| Enterarse de fallos de servicios | **EventBridge** (eventos de cambio de estado), alarmas de CloudWatch sobre métricas | EventBridge para "algo terminó mal" (job, crawler, ejecución, consulta); alarmas para umbrales sobre métricas (errores, retraso, cola) |
| Ver el estado de todo | **Dashboards de CloudWatch**, Managed Grafana | CloudWatch: nativo y 3 dashboards gratis. Grafana: varias fuentes o equipos que ya lo usan |
| Investigar logs | **CloudWatch Logs Insights**, OpenSearch | Logs Insights para consultas puntuales; OpenSearch para búsqueda y retención larga a gran escala |
| Trazas | X-Ray, Application Signals | Latencia entre servicios en aplicaciones; poco habitual en pipelines batch |
| Auditoría de la API | CloudTrail, CloudTrail Lake | Quién hizo qué y cuándo (por ejemplo, quién borró una tabla) |
| Coste: límites | **AWS Budgets** (real y **previsto**), acciones de Budgets | Avisar por umbrales; las acciones pueden aplicar una SCP o política que frene el gasto |
| Coste: lo inesperado | **Cost Anomaly Detection** | Detecta picos por servicio, cuenta o etiqueta con aprendizaje automático, sin umbrales fijos |
| Coste: analizar | **Cost Explorer**, Data Exports (CUR 2.0) + Athena | Cost Explorer para vistas rápidas; CUR para el detalle por recurso y hora en SQL |

## Qué se usa y por qué

- **Un único topic SNS** para todas las alertas, con política que solo deja publicar a estas reglas de EventBridge (`aws:SourceArn`) y a Budgets y Cost Anomaly Detection de esta cuenta (`aws:SourceAccount`).
- **4 reglas de EventBridge** para Glue job, Glue crawler, Step Functions y Athena. Cada una tiene un *input transformer* que convierte el evento JSON en una frase legible y una política de reintentos. Cubren **cualquier** recurso, también los que se creen mañana, sin una alarma por recurso.
- **Canario:** una máquina de estados que falla siempre, para probar la cadena entera (evento → regla → SNS) sin romper nada real.
- **Dashboard con `SEARCH()`:** cada widget busca las métricas que existan con `dea-lab` en el nombre (errores de Lambda, `IteratorAge`, ejecuciones fallidas, DLQ, WCU de DynamoDB, bytes de Athena). No hay que tocarlo al añadir o borrar proyectos.
- **Consultas guardadas de Logs Insights:** errores recientes y rendimiento de Lambda (duración media y p95, memoria máxima frente a asignada, arranques en frío). Sirven para ajustar la memoria con datos.
- **Budgets** con dos avisos: el 80 % **real** y el 100 % **previsto**. El previsto avisa a mitad de mes, cuando aún se puede corregir.
- **Cost Anomaly Detection** por servicio con aviso inmediato a partir de 1 USD de impacto.

## Arquitectura

```
Glue / Step Functions / Athena ── eventos de cambio de estado ──► EventBridge (4 reglas dea-lab-11-*)
        ▲                                                            │ input transformer: texto legible
        │ canario (Fail a propósito)                                 ▼
                                                         SNS dea-lab-11-alertas ──► email
AWS Budgets (80 % real, 100 % previsto) ───────────────────────────►│
Cost Anomaly Detection (por servicio, ≥ 1 USD) ────────────────────►│

CloudWatch: dashboard dea-lab-11-pipelines (widgets SEARCH sobre dea-lab)
            Logs Insights: dea-lab-11/lambda-errores-recientes, dea-lab-11/lambda-duracion-memoria-arranques
```

## Solución

| Fichero | Qué hace |
|---|---|
| [terraform/main.tf](terraform/main.tf) | Topic SNS con política, presupuesto, monitor y suscripción de anomalías, 4 reglas y destinos de EventBridge, canario, dashboard y 2 consultas guardadas (18 recursos) |

```powershell
cd terraform
copy terraform.tfvars.example terraform.tfvars   # tu email para recibir las alertas
terraform init
terraform apply
aws stepfunctions start-execution --state-machine-arn <salida canario> --region eu-north-1
terraform destroy
```

## Resultados (validación del 8-dic-2026)

- **Despliegue:** 18 recursos en **13 s**; `terraform destroy` en 41 s.
- **Patrones de EventBridge** probados con la API `TestEventPattern` (sin generar eventos reales): **8 de 8 correctos**. Cada regla se probó con un evento que debe dispararla (`FAILED`, `Failed`, `TIMED_OUT`) y otro que no (`SUCCEEDED`).
- **Cadena completa con el canario:** la ejecución terminó en `FAILED` y en el mismo minuto la regla `stepfunctions-fallida` registró `TriggeredRules = 1` e `Invocations = 1`, con `FailedInvocations = 0`. SNS registró `NumberOfMessagesPublished = 1`. Las métricas tardaron unos minutos en aparecer en CloudWatch: no sirven para comprobar al segundo.
- **Logs Insights** sobre la Lambda del [proyecto 10](../10-nosql-dynamodb/): 4 invocaciones, 193 ms de media, p95 de 195 ms, **94 MB usados de 256 asignados** y 4 arranques en frío. Bajar la memoria a 128 MB ahorraría la mitad del coste de cómputo de esa función, aunque cada arranque podría tardar algo más.
- **Coste:** el presupuesto muestra **0,0 USD** gastados este mes y Cost Explorer no devuelve ningún servicio con coste para diciembre. Es una cuenta del plan gratuito vinculada a una organización: el uso del laboratorio no aparece como coste. Por la misma razón, la cuenta no puede gestionar etiquetas de asignación de costes ni el CUR: eso se hace desde la cuenta de administración.
- **Cost Anomaly Detection** necesita unos 10 días de historial antes de empezar a detectar, así que en una prueba de minutos no se puede ver disparar.

## Ejercicios propuestos

1. Añade una **acción de Budgets** que, al 100 %, aplique una política IAM que deniegue `glue:StartJobRun` y `athena:StartQueryExecution`.
2. Crea una regla para `Glue Data Quality Evaluation Results Available` que avise solo si la puntuación baja de 1.
3. Desde la cuenta de administración: activa la etiqueta `Project` como etiqueta de asignación de costes y crea un monitor de anomalías por etiqueta (`Project = dea-lab`).
4. Configura un **Data Export (CUR 2.0)** a S3 y consulta con Athena el coste por recurso de cada proyecto.

## Conceptos DEA-C01

- CloudWatch: métricas, alarmas (estáticas, de anomalía y compuestas), dashboards, Logs, Logs Insights, filtros de métricas.
- EventBridge: patrones de eventos, *input transformer*, reintentos y DLQ de destinos; reglas programadas frente a Scheduler.
- CloudTrail para auditar la API; Config para el cumplimiento de la configuración.
- Gobierno del coste: etiquetas de asignación, Budgets y sus acciones, Cost Anomaly Detection, Cost Explorer, CUR.
- Métricas clave por servicio: Glue (DPU, `glue.driver.*`), Athena (`ProcessedBytes`), Kinesis (`IteratorAge`), DynamoDB (`ThrottledRequests`), SQS (`ApproximateAgeOfOldestMessage`).

## Limpieza

```powershell
terraform destroy   # borra presupuesto, monitor de anomalías, reglas, canario, dashboard y topic
```
