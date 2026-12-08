# 00 · Fundamentos: cómo elegir la arquitectura de datos en AWS

Guía de decisiones que usan el resto de proyectos. No hay que desplegar nada. Para cada pregunta de diseño se dan las opciones, cuándo conviene cada una y qué proyecto la pone en práctica.

## 1. ¿Data lake, data warehouse o lakehouse?

| Arquitectura | Qué es | Ventajas | Inconvenientes | En AWS |
|---|---|---|---|---|
| **Data warehouse** | Base de datos analítica con esquema fijo (*schema-on-write*) | Rendimiento y concurrencia para BI, SQL completo | Coste de cómputo permanente, solo datos estructurados | Redshift ([08](../08-data-warehouse-redshift/)) |
| **Data lake** | Ficheros en almacenamiento de objetos, esquema al leer (*schema-on-read*) | Barato, cualquier formato, almacenamiento y cómputo separados | Sin ACID; sin gobierno acaba siendo un "data swamp" | S3 + Glue + Athena ([01](../01-data-lake-serverless/)) |
| **Lakehouse** | Data lake con un formato de tabla abierto (ACID, *time travel*) | Lo mejor de ambos sobre un único almacenamiento | Requiere mantenimiento (compactación, snapshots) | S3 + Iceberg ([02](../02-lakehouse-iceberg/)), S3 Tables |
| **Data mesh** | Organización: cada dominio publica sus datos como producto | Escala organizativa | Necesita una plataforma y un gobierno comunes | Lake Formation + DataZone/SageMaker Catalog ([09](../09-gobierno-lake-formation/)) |

**Regla práctica:** S3 como almacenamiento único, Iceberg para las tablas que cambian, Athena para lo ad hoc y Redshift solo cuando hay BI con mucha concurrencia o SLA de latencia.

## 2. Zonas del data lake (arquitectura medallion)

| Zona | También llamada | Contenido | Formato habitual |
|---|---|---|---|
| raw | bronze, landing | El dato tal cual llega, inmutable | El de origen (CSV, JSON) |
| processed | silver, clean | Limpio, tipado, deduplicado, validado | Parquet o Iceberg |
| curated | gold, analytics | Agregados y modelos de negocio | Parquet o Iceberg, o tablas en Redshift |
| quarantine | rejected | Filas que no pasan la calidad, con el motivo | Parquet |

Nunca se modifica `raw`: es lo que permite reprocesar cuando cambia una regla de negocio.

## 3. ¿Batch o streaming?

| Latencia que necesita negocio | Patrón | Servicios |
|---|---|---|
| Horas o un día | Batch programado | Glue + Step Functions o MWAA ([05](../05-orquestacion-step-functions/), [13](../13-orquestacion-airflow/)) |
| Minutos | Micro-batch o eventos | S3 → EventBridge → Lambda ([04](../04-ingesta-eventos/)), Structured Streaming `availableNow` ([03](../03-optimizacion-spark/)) |
| Segundos | Streaming | Kinesis Data Streams, MSK, Managed Flink ([06](../06-streaming-kinesis/)) |
| Cambios de una base de datos | CDC | DMS, Zero-ETL ([07](../07-cdc-dms-iceberg/)) |

- **Lambda architecture:** una capa batch y una de streaming en paralelo. Es precisa, pero duplica la lógica.
- **Kappa architecture:** todo como stream, y el reprocesado se hace reproduciendo el log.
- **En la práctica:** micro-batch sobre S3 cubre la mayoría de casos por mucho menos coste. Solo se paga streaming real cuando negocio justifica la latencia de segundos.

## 4. ¿ETL o ELT?

| | ETL | ELT |
|---|---|---|
| Dónde se transforma | Antes de cargar (Glue, EMR, Lambda) | Dentro del destino (SQL en Redshift o Athena, dbt) |
| Cuándo | Datos sucios o voluminosos, formatos no tabulares, privacidad antes de cargar | El destino tiene cómputo de sobra y el equipo trabaja en SQL |
| Proyectos | [01](../01-data-lake-serverless/), [03](../03-optimizacion-spark/) | [08](../08-data-warehouse-redshift/) (staging + MERGE) |

**Zero-ETL** (por ejemplo Aurora → Redshift o DynamoDB → Redshift o SageMaker Lakehouse) replica sin pipelines propios. Conviene cuando el origen y el destino están soportados y no hace falta transformar antes.

## 5. Formatos de fichero

| Formato | Tipo | Úsalo para |
|---|---|---|
| CSV / JSON | Texto, por filas | Intercambio e ingesta en raw. Evítalo para analítica |
| **Parquet** | Columnar, comprimido | Analítica por defecto (Athena, Spark, Redshift Spectrum) |
| ORC | Columnar | Ecosistema Hive; equivalente a Parquet |
| Avro | Binario, por filas, con esquema | Streaming y Kafka (registro de esquemas, evolución) |
| **Iceberg** | Formato de tabla (sobre Parquet) | Tablas con UPDATE/DELETE/MERGE, *time travel*, evolución del esquema |

El tamaño de fichero objetivo es de 128 MB a 1 GB. Los ficheros pequeños son la causa más común de lentitud y de coste en S3, Athena y Spark.

## 6. Qué servicio para cada necesidad

| Necesidad | Primera opción | Alternativas y cuándo |
|---|---|---|
| Almacenar | S3 (Standard → IA/Glacier con lifecycle) | S3 Tables para Iceberg gestionado |
| Catalogar | Glue Data Catalog | Crawler si el esquema es desconocido; DDL si es fijo |
| Transformar en lotes | Glue Spark (Flex si no hay SLA) | EMR Serverless (Spark controlado), EMR en EC2 (cargas constantes y grandes), Lambda (ficheros pequeños) |
| Consultar ad hoc | Athena | Redshift Spectrum si ya existe Redshift |
| BI con mucha concurrencia | Redshift Serverless | Redshift aprovisionado si la carga es constante (más barato con reservas) |
| Ingesta en tiempo real | Kinesis Data Streams | MSK si ya se usa Kafka; Firehose si solo hay que entregar a S3 o Redshift sin lógica |
| Replicar bases de datos | DMS (CDC) | Zero-ETL; AppFlow para SaaS (Salesforce…); DataSync para ficheros on-premise |
| Orquestar | Step Functions | MWAA para DAGs complejos o equipos que ya usan Airflow; Glue Workflows para flujos que solo usan Glue |
| Calidad | Glue Data Quality | Deequ en EMR |
| Gobierno | Lake Formation | IAM y políticas de bucket si no hay permisos por columna o fila |
| NoSQL | DynamoDB | DocumentDB (API de MongoDB), Keyspaces (Cassandra) |
| Búsqueda y logs | OpenSearch | CloudWatch Logs Insights para logs de aplicación |
| BI | QuickSight | Power BI o Tableau conectados a Athena o Redshift |
| ML e IA | SageMaker, Bedrock | Athena ML, Redshift ML para inferencia desde SQL |

## 7. ¿Con qué se despliega la infraestructura?

| Herramienta | Ventajas | Inconvenientes |
|---|---|---|
| **Terraform** (usada aquí desde el proyecto 04) | Multicloud, la más pedida en ofertas, plan legible, gran ecosistema de módulos | Estado que hay que guardar y bloquear (ver [12](../12-iac-cicd/)) |
| AWS CDK | Lenguajes de programación reales, construcciones de alto nivel | Solo AWS; genera CloudFormation por debajo |
| CloudFormation | Nativo, sin estado que gestionar, StackSets | YAML verboso, menos expresivo |
| Scripts boto3 o CLI (proyectos 01-03) | Ves cada llamada a la API, ideal para aprender | No hay detección de deriva ni borrado declarativo |

## 8. Seguridad mínima en cualquier proyecto de datos

- Buckets privados (Block Public Access), cifrado por defecto (SSE-S3 o SSE-KMS si hay que auditar el uso de claves) y TLS obligatorio (`aws:SecureTransport`).
- Roles de servicio con mínimo privilegio y condición `aws:SourceAccount` o `aws:SourceArn` (protección *confused deputy*).
- Sin credenciales largas: roles, `aws login` y OIDC en CI/CD ([12](../12-iac-cicd/)). Los secretos de aplicación van en Secrets Manager.
- Permisos finos sobre los datos (columna, fila, etiquetas) con Lake Formation ([09](../09-gobierno-lake-formation/)); PII detectada con Macie.
- Auditoría con CloudTrail (API), CloudTrail Lake o los registros de acceso de S3.

## 9. Coste: los factores que más pesan

| Servicio | Qué se paga | Palanca principal |
|---|---|---|
| S3 | GB-mes y peticiones | Lifecycle a IA o Glacier, menos ficheros y más grandes |
| Athena | TB escaneados (mínimo 10 MB por consulta) | Parquet + particiones + workgroup con límite |
| Glue | DPU-hora (mínimo 1 min; crawler mínimo 10 min) | Flex, pocos workers, *pushdown*, bookmarks |
| Redshift Serverless | RPU-hora mientras hay consultas | Capacidad base baja, límite de uso, pausa automática |
| Kinesis | Shard-hora o modo bajo demanda | On-demand si el tráfico es irregular; Firehose si no hay lógica |
| NAT Gateway | Hora y GB procesados | VPC endpoints (Gateway para S3 y DynamoDB, gratis) |

Ver [11 · Observabilidad y costes](../11-observabilidad-costes/) para medirlo con datos reales.
