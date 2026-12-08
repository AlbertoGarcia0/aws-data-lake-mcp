# Arquitectura de datos en AWS: proyectos prácticos con el AWS MCP

15 proyectos que cubren lo importante de la ingeniería y la arquitectura de datos en AWS: data lake, lakehouse, streaming, CDC, data warehouse, orquestación, gobierno, NoSQL, observabilidad, IaC y datos para IA. Cada carpeta explica **las herramientas, las opciones que hay, cuál se usa y por qué**, y después la **solución desarrollada**.

Todo se construye desde Claude Code con el **AWS MCP Server**: tú describes qué quieres, el agente lo construye con barreras de seguridad y coste, y tú revisas y validas. Sirve también como preparación de la certificación **AWS Certified Data Engineer – Associate (DEA-C01)**.

## Proyectos

| # | Proyecto | Servicios | Estado |
|---|---|---|---|
| 00 | [Fundamentos: cómo elegir la arquitectura](proyectos/00-fundamentos/) | Guía de decisiones | Lectura |
| 01 | [Data lake serverless](proyectos/01-data-lake-serverless/) | S3, Glue Crawler y Catalog, Athena, Glue PySpark, Glue Data Quality | ✅ Validado |
| 02 | [Lakehouse con Apache Iceberg](proyectos/02-lakehouse-iceberg/) | Athena, Iceberg, S3 Tables | ✅ Validado |
| 03 | [Optimización de Spark y streaming simulado](proyectos/03-optimizacion-spark/) | Glue Spark, Structured Streaming | ✅ Validado |
| 04 | [Ingesta por eventos](proyectos/04-ingesta-eventos/) | S3, EventBridge, Lambda, SNS, Terraform | ✅ Validado |
| 05 | [Orquestación con Step Functions](proyectos/05-orquestacion-step-functions/) | Step Functions, Glue, EventBridge Scheduler, SNS | ✅ Validado |
| 06 | [Streaming en tiempo real](proyectos/06-streaming-kinesis/) | Kinesis Data Streams, Firehose, Lambda, Iceberg | 📝 Solo código |
| 07 | [CDC desde una base de datos](proyectos/07-cdc-dms-iceberg/) | RDS PostgreSQL, DMS, S3, Glue, Iceberg | 📝 Solo código |
| 08 | [Data warehouse con Redshift Serverless](proyectos/08-data-warehouse-redshift/) | Redshift Serverless, COPY, MERGE, Spectrum, UNLOAD | 📝 Solo código |
| 09 | [Gobierno con Lake Formation](proyectos/09-gobierno-lake-formation/) | Lake Formation, LF-Tags, filtros de fila y columna, Athena | 📝 Solo código |
| 10 | [NoSQL con DynamoDB](proyectos/10-nosql-dynamodb/) | DynamoDB, Streams, Lambda, S3 | ✅ Validado |
| 11 | [Observabilidad y costes](proyectos/11-observabilidad-costes/) | CloudWatch, EventBridge, SNS, Budgets, Cost Anomaly Detection | ✅ Validado |
| 12 | [IaC y CI/CD para datos](proyectos/12-iac-cicd/) | Terraform, estado en S3, GitHub Actions con OIDC, Checkov | 📝 Solo código |
| 13 | [Orquestación con Airflow (MWAA)](proyectos/13-orquestacion-airflow/) | MWAA Serverless, Airflow, Athena, Iceberg, SNS | ✅ Validado |
| 14 | [Datos para IA: RAG](proyectos/14-datos-para-ia-rag/) | Bedrock Knowledge Bases, S3 Vectors, Titan Embeddings, Nova | 📝 Código + infraestructura validada |

**✅ Validado:** desplegado y probado en una cuenta real con el AWS MCP, con los resultados en su README. **📝 Solo código:** código completo y explicado, pero no desplegado, porque el servicio está bloqueado en el plan gratuito (Kinesis, Firehose, DMS), tiene un coste por hora que no compensa para practicar (Redshift, MWAA aprovisionado) o exige un cambio a nivel de cuenta (administrador de Lake Formation, cuotas de Bedrock). Cada README explica el motivo concreto.

### Orden recomendado

`00 → 01 → 02 → 04 → 05 → 09 → 11` cubre el núcleo de un data lake en producción. Después, según el puesto: streaming (`06`, `03`), bases de datos (`07`, `10`), warehouse y BI (`08`), plataforma (`12`, `13`) o IA (`14`).

## Cómo está escrito cada proyecto

Todos los README siguen la misma estructura:

1. **El problema:** un caso realista de negocio.
2. **Herramientas y opciones:** qué ofrece AWS para resolverlo y cuándo conviene cada opción.
3. **Qué se usa y por qué:** la decisión y sus *trade-offs*.
4. **Arquitectura:** un diagrama.
5. **Solución:** los ficheros y cómo desplegarlos.
6. **Resultados o cómo comprobarlo**, **conceptos DEA-C01** y **limpieza**.

## Convenciones comunes

- **Región única:** `eu-north-1` (variable `region` en Terraform). Nada se crea fuera de ella.
- **IaC con Terraform** desde el proyecto 04. Los proyectos 01-03 usan scripts boto3 y CLI para ver cada llamada a la API.
- **Etiquetas en todo:** `Project=dea-lab` y `Proyecto=<carpeta>`, para atribuir costes y limpiar.
- **Coste mínimo por diseño:** serverless, bajo demanda, nada programado por defecto, y límites de coste (workgroups de Athena, `Timeout`, `MaxRetries=0`).
- **Limpieza siempre:** `terraform destroy` o el script de limpieza de cada carpeta.
- **Sin secretos en el repo:** credenciales temporales con `aws login`; los secretos de aplicación van en Secrets Manager.

```powershell
cd proyectos/04-ingesta-eventos/terraform
terraform init
terraform apply      # revisa el plan antes de escribir "yes"
terraform destroy    # al terminar
```

## Cómo se trabaja con el AWS MCP

```
 Tú (lenguaje natural)
   │
   ▼
 Claude Code ── reglas del proyecto (CLAUDE.md: región, coste, nivel de ayuda)
   │
   ▼  MCP (stdio)
 mcp-proxy-for-aws ── firma SigV4 con tu perfil de AWS CLI (credenciales temporales con `aws login`)
   │
   ▼
 AWS MCP Server (remoto) ── documentación y skills de AWS al día, y ejecución de llamadas a AWS
   │
   ▼
 Tu cuenta de AWS (S3, Glue, Athena, IAM, CloudWatch…)
```

Qué aporta frente a hacerlo a mano:
- **Documentación al día antes de actuar:** las reglas obligan al agente a consultar la documentación y las skills oficiales de AWS antes de cada servicio, en lugar de fiarse de lo que recuerda.
- **Código que queda escrito:** cada paso deja un script o un módulo de Terraform que se puede repetir. No hay clics que se pierden en la consola.
- **Medición integrada:** el mismo agente lanza la consulta, lee `DataScannedInBytes`, los DPU-segundos del job o el plan de Spark, y documenta el resultado.
- **Barreras explícitas:** las reglas de [CLAUDE.md](CLAUDE.md) limitan la región, obligan a explicar cada paso antes de ejecutarlo y a preguntar antes de borrar.

### Configuración

Requisitos: AWS CLI v2, [uv](https://docs.astral.sh/uv/) (para `uvx`), Terraform ≥ 1.10 y Claude Code.

```jsonc
// ~/.claude.json  →  "mcpServers"
"aws-mcp": {
  "command": "uvx",
  "args": ["mcp-proxy-for-aws@latest", "https://aws-mcp.us-east-1.api.aws/mcp",
           "--metadata", "INSTALL_SOURCE=aws-cli"],
  "env": { "AWS_MCP_PROXY_PROFILES": "default" }
}
```

```powershell
aws login            # credenciales temporales: no hay claves en el repo ni en un .env
claude               # dentro de esta carpeta, para que cargue CLAUDE.md
```

El endpoint del MCP está en `us-east-1`, pero los recursos se crean en la región del proyecto (`eu-north-1`), como exige `CLAUDE.md`. Si la sesión de AWS caduca con Claude Code abierto, haz `aws login` y reconecta el servidor con `/mcp`.

### Tiempos medidos (8 de diciembre de 2026)

Reconstrucción completa del [proyecto 01](proyectos/01-data-lake-serverless/) (pasos 1 a 5) **desde cero** a través del AWS MCP, borrando antes todo lo que existía. Los tiempos son de reloj, medidos dentro de cada llamada al MCP o leídos de las métricas de Glue y Athena.

| Fase | Qué hace el agente | Tiempo |
|---|---|---|
| Inventario | Revisa 7 servicios (S3, Glue, Athena, IAM, plan de la cuenta) en una sola llamada | 4,3 s |
| Limpieza inicial | Borra 17 recursos y 252 objetos de S3 | 16,9 s |
| 1. Ingesta | Genera 980 filas, crea un bucket seguro (privado, cifrado, etiquetado) y sube el CSV | 6,2 s |
| 2. Catálogo | Rol IAM con mínimo privilegio, base de datos y crawler, más la ejecución del crawler | 15 s + 35 s |
| 3. Athena | Workgroup con límite de coste y 3 consultas sobre raw | 1,4 s + 4,8 s |
| 4. ETL | Crea el Glue Job (Flex) y lo ejecuta | 2,6 s + 103 s (206 DPU-s) |
| 5. Data Quality | Ruleset y evaluación sobre raw, y job con cuarentena, **en paralelo con el paso 4** | 107 s y 89 s (178 DPU-s) |
| Verificación | 7 consultas de Athena, particiones y filas en cuarentena | 18 s |
| Limpieza final | Borra todo y comprueba que no queda nada | 15,6 s |

- **De la creación del bucket a la verificación final pasaron unos 5,5 minutos.** Casi todo ese tiempo es cómputo de Glue (crawler y jobs). Las llamadas a las APIs tardan segundos.
- **Reproducibilidad exacta:** con la semilla fija, todas las cifras coinciden con la primera ejecución del laboratorio. Son 42.918 B en raw, 941 filas limpias, 18 particiones, 556 B al filtrar un mes, una puntuación de DQ del 45 % y 20 filas en cuarentena.
- **Paralelismo:** el agente lanzó a la vez la evaluación de DQ, el ETL y el job de cuarentena, porque son independientes. A mano se suelen hacer uno detrás de otro.
- **Coste estimado de la ejecución:** de 0,15 a 0,20 USD, casi todo del crawler (con un mínimo facturado de 10 min) y de los dos jobs Flex. Es una estimación a partir de los DPU-segundos; la factura real tarda horas en aparecer.

### Limitaciones del sandbox del MCP

El código que el agente ejecuta con `run_script` va en un sandbox de Python con restricciones:

| Limitación | Cómo se resolvió |
|---|---|
| No se puede usar `import random` | PRNG propio con semilla fija ([01_ingesta](proyectos/01-data-lake-serverless/01_ingesta/generar_y_subir_ventas.py)), así que los datos son deterministas |
| No se pueden definir clases (`NameError: __build_class__ not found`) | El PRNG se reescribe con funciones y una lista como estado |
| No hay `StringIO`, `globals()` está bloqueado y no hay acceso a ficheros locales | El CSV se construye con `join`, y los ficheros locales se suben con una URL prefirmada (`get_presigned_url`) |

Los errores aparecen al instante y el agente los corrige en la siguiente llamada. Aun así, conviene saber que existen antes de escribir código pensado para el sandbox. Terraform, en cambio, se ejecuta en local con tus credenciales, y el MCP se usa para consultar la documentación, verificar y medir.
