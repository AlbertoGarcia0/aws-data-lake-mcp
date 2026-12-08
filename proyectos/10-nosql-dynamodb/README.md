# 10 · NoSQL con DynamoDB: diseño por patrones de acceso, Streams al data lake y exportación a S3

> **Estado:** ✅ validado en AWS el 8-dic-2026 · **Coste de la validación:** < 0,01 USD (bajo demanda, 120 items, Lambda en capa gratuita) · **IaC:** Terraform

## El problema

La aplicación de la tienda necesita leer el perfil de un cliente y sus pedidos en milisegundos y con cualquier volumen de tráfico, sin administrar servidores. Operaciones necesita ver los pedidos pendientes más recientes. Y analítica quiere todos esos cambios en el data lake sin hacer `Scan` sobre la tabla de producción.

## Herramientas y opciones

| Opción | Qué es | Cuándo elegirla |
|---|---|---|
| **DynamoDB** | Clave-valor y documentos serverless, latencia de milisegundos a cualquier escala | Patrones de acceso conocidos, mucho tráfico, sin joins. Opción por defecto en serverless |
| RDS / Aurora | Relacional con SQL y joins | Consultas ad hoc, transacciones complejas, integridad referencial |
| DocumentDB | Documentos con API compatible con MongoDB | Migrar aplicaciones MongoDB |
| Keyspaces | Cassandra gestionado | Migrar aplicaciones Cassandra |
| ElastiCache / MemoryDB | En memoria (Valkey/Redis) | Caché, sesiones, latencia de microsegundos |

| Decisión en DynamoDB | Opciones | Regla práctica |
|---|---|---|
| Capacidad | **Bajo demanda**, aprovisionada (+ auto scaling, reservas) | Bajo demanda si el tráfico es irregular o nuevo; aprovisionada si es estable y predecible |
| Índices | **GSI** (otra clave, en cualquier momento), LSI (misma PK, solo al crear la tabla) | GSI casi siempre; LSI solo si necesitas lectura fuerte sobre otra ordenación |
| Lectura | Eventual (½ RCU), fuerte (1 RCU), transaccional (2 RCU) | Eventual salvo que la lógica de negocio exija leer lo último escrito |
| Hacia el lake | **Streams + Lambda**, Kinesis Data Streams for DynamoDB, **exportación a S3**, Zero-ETL a Redshift o SageMaker Lakehouse | Streams para cambios casi en tiempo real; exportación para copias completas sin consumir capacidad |

## Qué se usa y por qué

- **Diseño de tabla única guiado por los patrones de acceso.** En NoSQL primero se escriben las preguntas y después la clave:

  | Patrón | Operación | Clave |
  |---|---|---|
  | Perfil de un cliente | `GetItem` | `PK = CLIENTE#007`, `SK = PERFIL` |
  | Pedidos de un cliente por rango de fechas | `Query` | `PK = CLIENTE#007`, `SK BETWEEN PEDIDO#2026-01 AND PEDIDO#2026-07` |
  | Pedidos por estado, los más recientes primero | `Query` sobre el GSI | `GSI1PK = ESTADO#PENDIENTE`, `ScanIndexForward = false` |

- **Bajo demanda:** sin capacidad que dimensionar; se paga por petición.
- **GSI con proyección `INCLUDE`:** el índice solo copia los atributos que usa la pantalla de operaciones, así ocupa y cuesta menos.
- **TTL** sobre `expira` para los pedidos entregados: DynamoDB los borra sin consumir capacidad de escritura.
- **PITR** (restauración a cualquier segundo de los últimos 35 días), que además es requisito de la **exportación a S3**.
- **Streams `NEW_AND_OLD_IMAGES` → Lambda → S3 en JSON Lines** por fecha: el mismo CDC que DMS en el [proyecto 07](../07-cdc-dms-iceberg/), pero nativo. Mapping con *bisect*, 3 reintentos y DLQ en SQS.

## Arquitectura

```
cargar_pedidos.py ──BatchWriteItem──► DynamoDB dea-lab-10-tienda  (bajo demanda, PITR, TTL, SSE)
                                         │  PK/SK + GSI1 (estado, fecha)
               GetItem / Query ◄─────────┤
                                         │ Streams (NEW_AND_OLD_IMAGES, 24 h)
                                         ▼
                                 Lambda archivador (python3.13 arm64) ──fallos──► SQS DLQ
                                         │
                                         ▼
                 s3://…/raw/dynamodb_cdc/fecha=YYYY-MM-DD/<id>.json   (INSERT/MODIFY/REMOVE)

                 ExportTableToPointInTime ──► s3://…/raw/dynamodb_export/  (copia completa, sin usar RCU)
```

## Solución

| Fichero | Qué hace |
|---|---|
| [terraform/main.tf](terraform/main.tf) | Tabla con GSI, TTL, PITR y Streams, bucket seguro, Lambda con su mapping, DLQ y rol de mínimo privilegio (11 recursos) |
| [lambda/archivador.py](lambda/archivador.py) | Convierte el formato de DynamoDB a JSON normal (`TypeDeserializer`) y escribe un fichero por lote con el tipo de evento y las imágenes antigua y nueva |
| [carga/cargar_pedidos.py](carga/cargar_pedidos.py) | Carga 20 clientes y 100 pedidos y ejecuta los 3 patrones más el antipatrón `Scan`, mostrando la capacidad consumida |

```powershell
cd terraform
terraform init
terraform apply
python ..\carga\cargar_pedidos.py --tabla dea-lab-10-tienda
terraform destroy
```

## Resultados (validación del 8-dic-2026)

La carga y las consultas se lanzaron desde el AWS MCP con la misma lógica que `cargar_pedidos.py`.

- **Despliegue:** 11 recursos en 55 s; `terraform destroy` en 51 s.
- **Carga:** 120 items en 3,1 s con 5 `BatchWriteItem`, y **220 unidades de escritura**. Cada pedido escribe en la tabla **y** en el GSI: 100 × 2 + 20 perfiles = 220. Un GSI duplica el coste de escritura de los items que proyecta.

| Operación | Items devueltos | Items leídos | Capacidad consumida |
|---|---|---|---|
| `Query` pedidos del cliente 7 en un rango | 1 | 1 | 0,5 RCU |
| `GetItem` perfil | 1 | 1 | 0,5 RCU |
| `Query` GSI, 5 pendientes más recientes | 5 | 5 | 0,5 RCU |
| `Query` GSI, todos los pendientes | 34 | 34 | 0,5 RCU |
| **`Scan` con filtro** (antipatrón) | 34 | **120** | **2,5 RCU** |

  El `Scan` devuelve lo mismo que la `Query` del GSI pero lee la tabla entera y cobra **5 veces más**. Con millones de items, la diferencia es de órdenes de magnitud. Los tiempos que veía el MCP (~550 ms) son la ida y vuelta del sandbox, no la latencia de DynamoDB.

- **Streams → S3:** 4 ficheros con **122 eventos**: 120 `INSERT`, 1 `MODIFY` (cambio de ciudad, con la imagen antigua `Sevilla` y la nueva `Valencia`) y 1 `REMOVE` (con la imagen borrada). Logs Insights sobre la Lambda: 4 invocaciones, 193 ms de media, 94 MB de 256 y 4 arranques en frío (un lote por shard del stream).
- **Exportación a S3** (`ExportTableToPointInTime`): completada en **94 s** con **119 items** (120 menos el perfil borrado), sin consumir capacidad de lectura de la tabla.
- **TTL:** los 33 pedidos entregados caducaron a los 2 minutos, pero **seguían en la tabla** al terminar la prueba. DynamoDB borra por TTL en segundo plano y puede tardar hasta unos días. Las lecturas que no deban ver items caducados tienen que filtrar `expira > ahora`.

## Ejercicios propuestos

1. Añade un patrón "pedido por `pedido_id`" sin hacer `Scan`: ¿otro GSI o cambiar el diseño de la clave?
2. Crea en Athena una tabla sobre `raw/dynamodb_cdc/` (JSON SerDe) y reconstruye el estado actual con `ROW_NUMBER` como en el [proyecto 07](../07-cdc-dms-iceberg/).
3. Activa Zero-ETL de DynamoDB a Redshift ([proyecto 08](../08-data-warehouse-redshift/)) y compáralo con este pipeline.
4. Simula una *hot partition*: escribe 1.000 pedidos del mismo cliente en un bucle y observa `ThrottledRequests`; repite con *write sharding* (`CLIENTE#007#<n>`).

## Conceptos DEA-C01

- Clave de partición y de ordenación, *hot partitions*, *write sharding*; tamaño máximo de item (400 KB).
- RCU y WCU: lectura eventual, fuerte y transaccional; bajo demanda frente a aprovisionado y auto scaling.
- GSI frente a LSI, proyecciones, índices *sparse*; `Query` frente a `Scan`.
- Streams (24 h, `NEW_AND_OLD_IMAGES`) frente a Kinesis Data Streams for DynamoDB; TTL; PITR y copias bajo demanda; exportación e importación con S3.
- DAX (caché en memoria para DynamoDB) y Global Tables (multi-región, activo-activo).

## Limpieza

```powershell
terraform destroy   # borra la tabla (y sus copias PITR), la Lambda, la DLQ y el bucket con los ficheros
```
