# 13 · Orquestación con Apache Airflow: MWAA Serverless (YAML) y DAG de Python

> **Estado:** ✅ validado en AWS el 8-dic-2026 (MWAA Serverless) · el DAG de Python para MWAA aprovisionado es solo código · **Coste de la validación:** ≈ 0,01-0,02 USD (MWAA Serverless cobra por minuto de tarea, con 1 minuto mínimo; Athena escanea KB) · **IaC:** Terraform + AWS CLI

## El problema

El pipeline de ventas del [proyecto 05](../05-orquestacion-step-functions/) está orquestado con Step Functions. Pero muchos equipos de datos ya trabajan con **Apache Airflow**: tienen decenas de DAGs, conocen sus conceptos (sensores, reintentos, `{{ ds }}`, *backfills*) y quieren el mismo modelo en AWS. La pregunta es cuál de los dos sabores de MWAA usar y cuánto cuesta tenerlo.

## Herramientas y opciones

| Opción | Qué es | Cuándo elegirla |
|---|---|---|
| **MWAA Serverless** (nov-2025) | Workflows en YAML; cada tarea corre en un worker efímero; sin entorno que mantener | Pipelines sobre servicios de AWS con operadores estándar; uso esporádico o variable. **Se paga solo por minuto de tarea** |
| MWAA aprovisionado | Entorno Airflow completo (scheduler, workers, interfaz web) en tu VPC | DAGs en Python con lógica dinámica, plugins, interfaz web, *pools*, conexiones; mucho volumen constante. **Se paga por hora aunque no corra nada**, y necesita VPC con subredes privadas |
| Step Functions | Máquina de estados de AWS ([proyecto 05](../05-orquestacion-step-functions/)) | Orquestación nativa sin conocer Airflow; integración `.sync` con más de 200 servicios |
| Glue Workflows | Disparadores entre crawlers y jobs de Glue | Solo si todo es Glue |
| Airflow propio (EKS, EC2) | Lo instalas y operas tú | Control total; casi nunca compensa la operación |

| MWAA | Serverless (YAML) | Aprovisionado (Python) |
|---|---|---|
| Definición | YAML con operadores de la lista admitida | Fichero `.py` en `s3://…/dags/` |
| Código propio | `PythonOperator`/`BashOperator` con un paquete `--code` | Cualquier Python, `requirements.txt`, plugins |
| Parámetros de DAG | `dag_id`, `schedule`, `start_date`, `end_date` | Todos (`catchup`, `max_active_runs`, callbacks…) |
| Límites por tarea | 0-3 reintentos, `retry_delay` ≤ 300 s, `execution_timeout` ≤ 3600 s | Los que configures |
| Credenciales | Un **rol de ejecución por workflow** (sin `aws_conn_id`) | Rol del entorno + conexiones de Airflow |
| Red | Sin VPC por defecto (opcional) | VPC obligatoria |

## Qué se usa y por qué

- **MWAA Serverless**: para un pipeline diario de minutos, un entorno aprovisionado estaría encendido 24 h para trabajar 5 minutos. Aquí cada tarea cuesta lo que dura.
- **Solo operadores gestionados** (`S3KeySensor`, `AthenaOperator`, `SnsPublishOperator`): no hace falta paquete de código y la validación del YAML es síncrona al crear el workflow.
- **El mismo pipeline que el 05, en SQL**: Athena hace la transformación (CSV → Iceberg) en lugar de un job de Glue; para cientos de filas o pocos GB, Athena es más barato y arranca antes.
- **Idempotencia con `{{ ds }}`**: la carga se identifica por la fecha lógica de la ejecución. `DELETE` + `INSERT` de esa fecha en Iceberg: relanzar nunca duplica.
- **Puerta de calidad sin código**: si no hay filas, hay nulos o importes ≤ 0, la consulta hace `CAST('CALIDAD_KO' AS integer)`, falla, y el workflow se detiene antes de avisar de éxito.
- **Proyección de particiones** en la tabla raw: Athena deduce la partición `fecha_carga` de la ruta sin crawler ni `MSCK REPAIR`.
- **Sin programación en el laboratorio** (`schedule: null`): solo corre a mano. Para producción, el comentario del YAML trae el cron `9 4 * * *`: fuera de hora punta y en un minuto distinto de :00, para no coincidir con todos los demás DAGs del mundo.
- **Seguridad**: rol de ejecución propio con permisos exactos (lectura de `landing/`, escritura en `curated/` y `athena-results/`, sus tablas de Glue, su topic y su log group), confianza en `airflow-serverless.amazonaws.com` con `aws:SourceAccount`, bucket privado con TLS obligatorio y SNS cifrado.
- **Terraform + CLI**: el proveedor `hashicorp/aws` (6.75) aún no tiene recurso para MWAA Serverless, solo `aws_mwaa_environment`. Terraform crea todo lo demás y deja preparada la entrada de `create-workflow`. Alternativa 100 % IaC: CloudFormation `AWS::MWAAServerless::Workflow` (o el proveedor `awscc`).

## Arquitectura

```
s3://…/landing/ventas/fecha_carga=YYYY-MM-DD/ventas.csv
        │
        ▼
MWAA Serverless · workflow dea-lab-13-ventas (rol dea-lab-13-workflow-role)
  esperar_fichero (S3KeySensor, {{ ds }})
        ├──► crear_tabla_raw    (Athena: CSV + proyección de particiones)
        └──► crear_tabla_curada (Athena: Iceberg)
                 └──► borrar_carga (DELETE día) ──► insertar_carga (INSERT … SELECT con limpieza)
                          ──► control_calidad (falla si filas = 0, nulos o importes ≤ 0)
                                  ──► notificar (SNS)
Logs de cada tarea ──► CloudWatch /aws/mwaa-serverless/dea-lab-13
```

## Solución

| Fichero | Qué contiene |
|---|---|
| [workflow/ventas_diarias.yaml.tftpl](workflow/ventas_diarias.yaml.tftpl) | El workflow YAML de MWAA Serverless (plantilla: Terraform rellena bucket, base de datos, workgroup y topic) |
| [dags/ventas_diarias.py](dags/ventas_diarias.py) | El mismo pipeline como DAG de Python para MWAA aprovisionado, con lo que solo Python permite: callback de fallo, `catchup=False`, `max_active_runs=1`, backoff exponencial |
| [terraform/main.tf](terraform/main.tf) | Bucket con el CSV del día y el YAML renderizado, base de datos de Glue, workgroup de Athena (tope de 100 MB por consulta), topic SNS cifrado, log group y rol de ejecución (12 recursos) |

```powershell
cd terraform
terraform init
$hoy = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd")   # {{ ds }} de una ejecución manual = fecha UTC
terraform apply -var fecha_carga=$hoy

terraform output -raw cli_input_crear_workflow | Out-File -Encoding ascii crear.json
aws mwaa-serverless create-workflow --cli-input-json file://crear.json --region eu-north-1   # valida el YAML
aws mwaa-serverless start-workflow-run --workflow-arn <WorkflowArn> --region eu-north-1
aws mwaa-serverless get-workflow-run --workflow-arn <WorkflowArn> --run-id <RunId> --region eu-north-1
aws mwaa-serverless list-task-instances --workflow-arn <WorkflowArn> --run-id <RunId> --region eu-north-1
```

Cambiar el YAML: edítalo, `terraform apply` (sube la nueva versión) y `aws mwaa-serverless update-workflow --workflow-arn <arn> --role-arn <rol> --definition-s3-location Bucket=<bucket>,ObjectKey=workflows/ventas_diarias.yaml`.

## Resultados (validación del 8-dic-2026)

- **Despliegue:** 12 recursos en ~7 s; `delete-workflow` + `terraform destroy` en 9 s. `create-workflow` validó el YAML al crearlo (los errores de esquema salen aquí, no al ejecutar).
- **Ejecución 1:** `SUCCESS` en **253 s** de principio a fin. Las 7 tareas suman **~66 s** de trabajo real:

  | Tarea | Duración |
  |---|---|
  | `esperar_fichero` | 12 s |
  | `crear_tabla_raw` / `crear_tabla_curada` (en paralelo) | 8 s / 7 s |
  | `borrar_carga` | 8 s |
  | `insertar_carga` | 12 s |
  | `control_calidad` | 11 s |
  | `notificar` | 8,5 s |

  El resto es la planificación de cada tarea en un worker nuevo (decenas de segundos entre tareas): MWAA Serverless optimiza coste, no latencia. Como cada tarea factura mínimo 1 minuto, la ejecución consume **7 minutos de tarea**.
- **Datos:** la tabla Iceberg `ventas` tiene **283 filas** para `fecha_carga = 2026-12-08`, las mismas que dejó el job de Glue del proyecto 05 (300 menos 13 cantidades y 4 precios vacíos o no positivos), 9 categorías y 146.537,12 de importe total. La consulta de comprobación escaneó 1.140 bytes.
- **`{{ ds }}`** en una ejecución manual se resolvió a la fecha UTC del lanzamiento: el sensor encontró el fichero en su primera comprobación.
- **Aviso:** SNS registró `NumberOfMessagesPublished = 1`. Cada tarea deja su log en `/aws/mwaa-serverless/dea-lab-13` (un *stream* por tarea e intento).
- **Retraso de la API:** `get-workflow-run` siguió mostrando `RUNNING` casi 2 minutos después de que la última tarea terminase; los logs y `list-task-instances` van por delante.
- **Idempotencia:** una segunda ejecución del mismo día (`SUCCESS` en 239 s) dejó la tabla en **283 filas**, no 566. El historial de Iceberg (`"ventas$snapshots"`) muestra exactamente lo que hizo cada ejecución:

  | Snapshot (UTC) | Operación | Añadidas | Borradas | Total |
  |---|---|---|---|---|
  | 19:02:16 | `append` (ejecución 1) | 283 | | 283 |
  | 19:07:34 | `delete` (ejecución 2) | | 283 | 0 |
  | 19:08:20 | `append` (ejecución 2) | 283 | | 283 |

  El `DELETE` de la primera ejecución no generó snapshot porque la tabla estaba vacía. **Contrapartida:** durante 46 s la partición del día estuvo vacía para quien consultase. Si eso importa, sustituye `borrar_carga` + `insertar_carga` por un único `MERGE` (como en el [proyecto 07](../07-cdc-dms-iceberg/)), que se confirma en un solo snapshot.

## Ejercicios propuestos

1. Rompe la calidad: sube un CSV con todas las cantidades vacías para otra fecha y comprueba que `control_calidad` falla y `notificar` no se ejecuta. Añade una regla de EventBridge (como en el [proyecto 11](../11-observabilidad-costes/)) que avise del fallo.
2. Sustituye las consultas de limpieza por un `GlueJobOperator` que reutilice el [script del proyecto 01](../01-data-lake-serverless/04_etl/glue_job_ventas.py) y compara coste y duración.
3. Añade una tarea `PythonOperator` con un paquete `--code` que compruebe el número de filas con boto3 en lugar del truco del `CAST`.
4. Despliega `dags/ventas_diarias.py` en un entorno MWAA aprovisionado `mw1.micro` durante una hora, compara la experiencia (interfaz web, *backfill* con `catchup`) y destrúyelo.

## Conceptos DEA-C01

- Orquestación: MWAA frente a Step Functions frente a Glue Workflows; disparadores por evento y por horario (EventBridge, Scheduler).
- Conceptos de Airflow: DAG, tarea, operador, sensor, `schedule`, reintentos, `execution_timeout`, plantillas Jinja (`{{ ds }}`), idempotencia y *backfill*.
- MWAA: entorno, bucket de DAGs, `requirements.txt`, plugins, rol de ejecución, red privada; MWAA Serverless y su facturación por tarea.
- Athena: CTAS/INSERT, Iceberg (`DELETE`, `MERGE`), proyección de particiones, workgroups con límite de bytes.

## Limpieza

```powershell
aws mwaa-serverless delete-workflow --workflow-arn <WorkflowArn> --region eu-north-1   # antes de destruir el rol
terraform destroy -var fecha_carga=$hoy
```
