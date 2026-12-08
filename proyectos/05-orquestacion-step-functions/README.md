# 05 · Orquestación con Step Functions: crawler → ETL → Data Quality → aviso

> **Estado:** ✅ validado en AWS el 8-dic-2026 · **Coste por ejecución:** ~0,15-0,20 USD (crawler, job Flex y evaluación de DQ; las transiciones de Step Functions entran en la capa gratuita) · **IaC:** Terraform

## El problema

En el [proyecto 01](../01-data-lake-serverless/) cada paso se lanzaba a mano: el crawler, el job ETL y la evaluación de calidad. En producción eso tiene que ocurrir solo, cada mañana, en orden, con reintentos cuando Glue está saturado y con un aviso tanto si va bien como si falla. Si los datos no pasan la calidad, nadie debería consumirlos sin enterarse.

## Herramientas y opciones

| Opción | Qué es | Cuándo elegirla |
|---|---|---|
| **AWS Step Functions** | Máquina de estados gestionada (ASL), más de 200 integraciones nativas, `.sync` para esperar a Glue, EMR, ECS o Batch | Orquestar servicios de AWS con reintentos, ramas y auditoría visual. **Opción por defecto en serverless** |
| Glue Workflows | Disparadores y dependencias entre crawlers y jobs de Glue | Solo si **todo** es Glue y el flujo es lineal |
| Amazon MWAA (Airflow) | Airflow gestionado | Muchos DAGs, dependencias entre sistemas, equipo que ya usa Airflow (ver el [proyecto 13](../13-orquestacion-airflow/)). Aprovisionado: coste por hora fijo; Serverless: por minuto de tarea |
| Lambda Durable Functions | Orquestación en código Python o Node con *checkpoints* | Cuando los pasos son tu propio código en Lambda. No tiene `.sync` para esperar a Glue |
| EventBridge Scheduler | Programación con cron o rate, zona horaria, reintentos y DLQ | El **disparador** temporal, no la orquestación |

| Step Functions | Standard | Express |
|---|---|---|
| Duración máxima | 1 año | 5 minutos |
| Semántica | Exactamente una vez | Al menos una vez o como mucho una vez |
| `.sync` y callbacks | Sí | **No** |
| Precio | Por transición de estado | Por ejecución y duración |

## Qué se usa y por qué

- **Step Functions Standard:** el ETL tarda minutos y hay que esperar a que termine (`glue:startJobRun.sync`); Express no admite `.sync`. Además, el historial de 90 días sirve de auditoría.
- **JSONata en lugar de JSONPath:** es el lenguaje recomendado hoy. `Arguments` y `Output` sustituyen a 5 campos de JSONPath, y las variables (`Assign`) guardan datos para estados posteriores sin arrastrarlos en la salida.
- **Sondeo con `Wait` + `Get*`** para el crawler y la evaluación de DQ, porque no tienen integración `.sync`. El job ETL sí la tiene.
- **Reintento solo para `Glue.ConcurrentRunsExceededException`**, con *backoff*. Un error de código no se reintenta: falla y avisa.
- **Puerta de calidad:** si la puntuación de Glue DQ queda por debajo del umbral (por defecto, 100 %), la ejecución termina en `Fail` con las reglas fallidas en el aviso.
- **EventBridge Scheduler `DISABLED` por defecto:** nada se ejecuta solo ni genera coste hasta que pones `programacion_activa = true`.
- **Seguridad:** roles separados (Glue, Step Functions, Scheduler) con mínimo privilegio, `iam:PassRole` limitado a Glue, `aws:SourceAccount` en todas las relaciones de confianza y logs sin datos de ejecución (`include_execution_data = false`).

## Arquitectura

```
EventBridge Scheduler (cron 06:00 Europe/Madrid, DISABLED por defecto)
        │ states:StartExecution
        ▼
┌──────────────────────── Step Functions (Standard, JSONata) ────────────────────────┐
│ IniciarCrawler ─► Esperar 20 s ─► EstadoCrawler ─► ¿READY + SUCCEEDED? ──no──┐      │
│                       ▲                                   │ sí               │      │
│                       └───────────── RUNNING ─────────────┘                  │      │
│ EjecutarETL (glue:startJobRun.sync, reintento si hay ejecuciones concurrentes)│      │
│ IniciarCalidad ─► Esperar 30 s ─► EstadoCalidad ─► ResultadoCalidad          │      │
│ ¿puntuación ≥ umbral? ── sí ─► NotificarExito (SNS) ─► fin                   │      │
│                         no ─► NotificarFallo (SNS) ─► Fail ◄─────────────────┘      │
└─────────────────────────────────────────────────────────────────────────────────────┘
Alarma CloudWatch: ExecutionsFailed > 0 ─► SNS
```

## Solución

| Fichero | Qué contiene |
|---|---|
| [pipeline.asl.json](pipeline.asl.json) | Definición de la máquina de estados en JSONata (plantilla de Terraform: `${crawler}`, `${job}`…) |
| [reglas_processed.dqdl](reglas_processed.dqdl) | Reglas de calidad sobre la tabla limpia |
| [terraform/main.tf](terraform/main.tf) | Bucket con datos de ejemplo, crawler, job (reutiliza el [script del proyecto 01](../01-data-lake-serverless/04_etl/glue_job_ventas.py)), ruleset, Step Functions, Scheduler, SNS, alarma y 3 roles IAM (21 recursos) |
| [datos/ventas.csv](datos/ventas.csv) | 300 ventas con suciedad intencionada (nulos, negativos, categorías mal escritas) |

```powershell
cd terraform
terraform init
terraform apply
aws stepfunctions start-execution --state-machine-arn <salida state_machine_arn> --region eu-north-1
```

## Resultados (validación del 8-dic-2026)

Ejecución `validacion-1`, lanzada a mano con el Scheduler desactivado: **`SUCCEEDED` en 5 min 11 s**, 27 estados visitados.

| Fase | Desde el inicio | Duración | Detalle |
|---|---|---|---|
| Crawler | 0 s | 40,7 s | 2 vueltas del bucle `Esperar → Estado → ¿terminado?` |
| ETL (`startJobRun.sync`) | 40,7 s | 118,5 s | Job de 106 s y **213 DPU-segundos** en Flex (~0,016 USD) |
| Data Quality | 159,2 s | 151,8 s | 5 vueltas de sondeo. La evaluación en sí tarda 10,5 s; el resto es arranque de la capacidad de Glue |
| Puerta de calidad y aviso | 311 s | 0,2 s | `CalidadSuficiente` → `NotificarExito` |

- **Limpieza:** 300 filas en raw y **283 en processed**. El job descarta 17 filas (cantidad vacía o negativa, precio vacío) y corrige las categorías en minúsculas o con espacios. Escribe 12 particiones `anio/mes`.
- **Calidad: 100 %, 6 de 6 reglas.** `RowCount` = 283, completitud de `fecha` e `importe` = 1, mínimo de `cantidad` = 1, mínimo de `precio` = 14,37 y categorías válidas = 100 %. Las mismas reglas sobre raw habrían fallado, porque ahí hay cantidades de -2 y nulos: por eso la calidad se mide **después** del ETL.
- **Salida de la ejecución:** `{"estado":"OK","etl":{"segundos":106,"dpuSegundos":213},"puntuacionCalidad":1}`. Los datos de `etl` salen de las variables `Assign`, sin arrastrarlos estado a estado.
- **Dónde se va el tiempo:** las llamadas de Step Functions tardan milisegundos. Casi todo es arranque de Glue: el job y la evaluación de DQ esperan cada uno 1-2 minutos a tener capacidad. Para lotes pequeños, Lambda o Athena (`INSERT INTO … SELECT`) terminarían antes; Glue compensa cuando el volumen crece.
- **Despliegue:** `terraform apply` crea los 21 recursos; `terraform destroy` los borra en 41 s. Los log groups que Glue crea por su cuenta (`/aws-glue/jobs/*`, `/aws-glue/crawlers`, `/aws-glue/data-quality/*`) quedan fuera de Terraform y hay que borrarlos aparte.

## Ejercicios propuestos

1. Cambia el sondeo del crawler por una regla de EventBridge (`Glue Crawler State Change`) que reanude la ejecución con `.waitForTaskToken`.
2. Encadena el [proyecto 04](../04-ingesta-eventos/): que cada fichero válido en `raw/` arranque esta máquina de estados.
3. Procesa varias tablas en paralelo con un estado `Map` (`MaxConcurrency = 2` para no saturar Glue).
4. Prueba el estado `CalidadSuficiente` sin desplegar, con la API `TestState` y un resultado simulado.

## Conceptos DEA-C01

- Step Functions frente a MWAA frente a Glue Workflows; Standard frente a Express.
- Patrones de integración: *request-response*, `.sync`, `.waitForTaskToken`.
- Reintentos con *backoff* y `Catch`; idempotencia del job (`purge_s3_path`).
- EventBridge Scheduler frente a reglas programadas de EventBridge.

## Limpieza

```powershell
terraform destroy
```
