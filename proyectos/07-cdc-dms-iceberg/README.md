# 07 · CDC desde una base de datos: RDS PostgreSQL → DMS Serverless → S3 → Iceberg

> **Estado:** 📝 solo código (Terraform validado con `terraform validate`, no desplegado) · **Motivo:** DMS no está disponible en el plan gratuito de la cuenta y RDS más DMS cuestan por hora · **Coste estimado si se despliega:** ~0,10-0,20 USD por hora (DMS Serverless de 1-2 DCU más RDS db.t4g.micro). Destruye en cuanto termines

## El problema

Los pedidos y clientes viven en una base de datos PostgreSQL de la aplicación (OLTP). Analítica necesita esos datos en el data lake **casi en tiempo real** y con su **estado actual**: si un cliente cambia de ciudad o pide que le borren (RGPD), el lake debe reflejarlo. Las restricciones son:

- No se puede cargar la base de datos de producción con `SELECT *` cada hora.
- Hay que guardar también el **histórico de cambios** para auditoría.

## Herramientas y opciones

| Opción | Cómo funciona | Cuándo elegirla |
|---|---|---|
| Extracción por lotes (`SELECT` con marca de agua `updated_at`) | Glue JDBC o Lambda lee las filas nuevas o cambiadas | Tablas pequeñas y sin borrados. **No ve los `DELETE`** y carga el origen |
| **AWS DMS (CDC)** | Lee el log de transacciones (WAL en PostgreSQL, binlog en MySQL): carga inicial y luego cada `INSERT`/`UPDATE`/`DELETE` | Origen relacional hacia S3, Kinesis, Redshift u otra base de datos. Ve los borrados y no carga el origen |
| DMS Serverless frente a instancia | Serverless escala en DCU y se para solo tras la carga completa; la instancia la dimensionas tú | Serverless para cargas variables o laboratorios. Instancia si el volumen es estable y quieres control fino |
| **Zero-ETL** (Aurora/RDS → Redshift o SageMaker Lakehouse) | Replicación gestionada, sin pipeline propio | Origen y destino soportados y sin transformación previa. Es la opción más simple si encaja |
| Debezium + MSK Connect | CDC open source sobre Kafka | Ya hay Kafka o se necesita el stream de cambios para varios consumidores |
| Glue Zero-ETL o AppFlow | Integraciones gestionadas desde SaaS (Salesforce, SAP…) | Orígenes SaaS en lugar de bases de datos |

| Destino de DMS | Para qué |
|---|---|
| **S3 (Parquet)** | Zona raw inmutable con todos los cambios, consolidada después con `MERGE` (lo que se hace aquí) |
| Kinesis Data Streams | Consumir los cambios en tiempo real (por ejemplo, con Firehose a Iceberg, como en el [proyecto 06](../06-streaming-kinesis/)) |
| Redshift | Replicar directamente al warehouse |

## Qué se usa y por qué

- **DMS Serverless con `full-load-and-cdc`:** primero copia el estado inicial y luego sigue el WAL. Tope de 2 DCU para acotar el coste.
- **Destino S3 en Parquet con columna `Op` y `ts_cambio`:** raw guarda **todos** los cambios, no solo el estado final. Eso permite auditar y reprocesar. `include_op_for_full_load` marca también la carga inicial con `I`, así el `MERGE` trata todo igual.
- **Consolidación con `MERGE INTO` en Athena sobre Iceberg** (ver [proyecto 02](../02-lakehouse-iceberg/)): sin clúster, en SQL, idempotente.
  - Se queda solo con el **último cambio de cada clave** (`ROW_NUMBER`) y procesa solo lo posterior al último `ts_cambio` aplicado.
- **Requisitos de PostgreSQL para CDC**, que son lo que más falla en la práctica:
  - `rds.logical_replication = 1`, que pone `wal_level = logical` (parámetro estático: hay que reiniciar si cambias el grupo de una instancia existente).
  - Backups automáticos activos y **clave primaria en cada tabla**.
  - `heartbeat_enable` en el endpoint: sin cambios, el slot de replicación no avanza y retiene WAL hasta llenar el disco.
- **Secreto en Secrets Manager** con el formato que pide DMS (host, port, username, password). La contraseña la genera Terraform y no aparece en el código.
- **Red:** la base de datos solo acepta conexiones del security group de DMS y de tu IP (`mi_ip_cidr`), con TLS (`ssl_mode = require`) y almacenamiento cifrado.

## Arquitectura

```
psql (tu IP) ──► RDS PostgreSQL 17  db.t4g.micro  (rds.logical_replication = 1)
                       │ WAL (slot de replicación lógica)
                       ▼
              DMS Serverless  full-load-and-cdc  (1-2 DCU)
                       │ credenciales desde Secrets Manager
                       ▼
s3://…/raw/public/clientes/  LOAD00000001.parquet (Op = I)  +  20261208-….parquet (Op = I/U/D, ts_cambio)
                       │ tabla externa dea_lab_07_db.cdc_clientes (histórico completo)
                       ▼
Athena  MERGE INTO … USING (último cambio por cliente_id) …
                       ▼
s3://…/iceberg/clientes/   dea_lab_07_db.clientes  (estado actual, 991 filas)
```

## Solución

| Fichero | Qué hace |
|---|---|
| [terraform/main.tf](terraform/main.tf) | Security groups, RDS PostgreSQL con grupo de parámetros CDC, secreto, bucket seguro, roles de DMS (incluido `dms-vpc-role`), endpoints, replicación Serverless, base de datos de Glue y workgroup de Athena con límite de 100 MB |
| [sql/01_origen.sql](sql/01_origen.sql) | Tabla `clientes`, carga de 1.000 filas y los cambios (1 alta, 51 modificaciones, 10 bajas) más la vigilancia del slot |
| [sql/02_athena_merge.sql](sql/02_athena_merge.sql) | Tabla externa sobre los Parquet de DMS, tabla Iceberg y el `MERGE` idempotente con las comprobaciones |

El orden importa: la replicación se arranca **después** de crear las tablas en el origen.

```powershell
cd terraform
copy terraform.tfvars.example terraform.tfvars        # pon tu IP pública en mi_ip_cidr
terraform init
terraform apply                                       # RDS tarda ~5-10 min
# psql: ejecuta los bloques 1 y 2 de sql/01_origen.sql
terraform apply -var iniciar_replicacion=true         # arranca DMS (carga inicial + CDC)
# psql: cuando la replicación esté "en curso", ejecuta los bloques 3 a 5
# Athena (workgroup dea-lab-07): sql/02_athena_merge.sql
terraform destroy
```

## Cómo comprobarlo

- **Raw:** `SELECT op, count(*)` sobre `cdc_clientes` devuelve 1.001 `I`, 51 `U` y 10 `D`.
- **Estado actual:** `clientes` tiene 991 filas, 50 en Málaga, el cliente 1 con `cambiado@ejemplo.com` y no existen del 991 al 1000. Los mismos números que el `SELECT` del bloque 4 en PostgreSQL.
- **Idempotencia:** relanza el `MERGE`; no cambia nada porque no hay cambios con `ts_cambio` posterior.
- **Slot de replicación:** el bloque 5 del origen muestra `active = true` y poco WAL retenido. Para la tarea de DMS unos minutos y verás crecer `wal_retenido`.

## Limitaciones conocidas

- Si dos cambios de la misma fila tienen el mismo `ts_cambio` (misma transacción), `ROW_NUMBER` no sabe cuál es el último. En producción se ordena además por la posición en el log (por ejemplo, con un atributo de cabecera como `AR_H_CHANGE_SEQ` en una regla de transformación).
- DMS no replica todos los cambios de esquema (DDL) a S3. Añadir una columna exige revisar la tabla externa y la tabla Iceberg (`ALTER TABLE … ADD COLUMNS`).
- `publicly_accessible = true` solo para el laboratorio. En producción, la base de datos va en subredes privadas y se accede por un bastión o por SSM.

## Ejercicios propuestos

1. Programa el `MERGE` con Step Functions (`athena:startQueryExecution.sync`) siguiendo el [proyecto 05](../05-orquestacion-step-functions/).
2. Cambia el destino de DMS a Kinesis Data Streams y conecta el [proyecto 06](../06-streaming-kinesis/): CDC en segundos en lugar de minutos.
3. Compara con **Zero-ETL** de RDS PostgreSQL a Redshift Serverless ([proyecto 08](../08-data-warehouse-redshift/)): cuántas piezas desaparecen.
4. Añade una regla de transformación en el mapeo de tablas que excluya la columna `email` (PII) antes de que salga del origen.

## Conceptos DEA-C01

- CDC basado en log frente a extracción por marca de agua; por qué la marca de agua no ve los borrados.
- DMS: instancia frente a Serverless, endpoints, tareas `full-load`, `cdc` y `full-load-and-cdc`, mapeo de tablas (selección y transformación), validación de datos.
- Requisitos por motor: `wal_level = logical` en PostgreSQL, binlog `ROW` en MySQL; clave primaria para aplicar `UPDATE` y `DELETE`.
- Patrón *upsert* en el lake: raw inmutable con todos los cambios, y processed en Iceberg con `MERGE` (*merge-on-read* en Athena).
- Zero-ETL como alternativa gestionada; SCT para migraciones heterogéneas (por ejemplo, Oracle → PostgreSQL).

## Limpieza

```powershell
terraform destroy   # borra RDS (sin snapshot final), DMS, secreto, bucket y roles
```

Si `crear_rol_dms_vpc = true`, el destroy también borra `dms-vpc-role`. Si otro proyecto de la cuenta usa DMS, pon `false` y déjalo.
