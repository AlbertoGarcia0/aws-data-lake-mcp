# 09 · Gobierno del data lake con Lake Formation: LF-Tags, filtros de fila y columna

> **Estado:** ✅ validado en AWS el 8-dic-2026 · **Coste:** ≈ 0 (Lake Formation no cobra por permisos; Athena cobra por datos escaneados, aquí KB) · **IaC:** Terraform · **Requisito:** ejecutar como **administrador de Lake Formation** (paso 0)

## El problema

El lake ya tiene datos de clientes con **PII** (email, teléfono) y datos sensibles (saldo). Con solo IAM y políticas de bucket, el acceso es todo o nada por prefijo de S3: no se puede decir "este analista ve la tabla entera menos dos columnas" ni "este comercial ve solo los clientes de su ciudad". Y con cientos de tablas, dar permisos tabla a tabla no escala: cada tabla nueva es un ticket.

## Herramientas y opciones

| Necesidad | Opciones en AWS | Cuándo elegir cada una |
|---|---|---|
| Permisos finos sobre tablas | **Lake Formation**, políticas IAM + bucket, permisos de Redshift | Lake Formation: columna, fila y celda sobre el catálogo de Glue, aplicado en Athena, Glue, EMR, Redshift Spectrum y SageMaker. IAM: solo a nivel de objeto S3 |
| Escalar los permisos | **LF-Tags (TBAC)**, permisos por recurso (*named resources*) | Tags: clasifica una vez y concede por expresión (`dominio=clientes AND confidencialidad=publico`); una tabla nueva bien etiquetada queda cubierta sola |
| Fila y columna | **Filtros de datos** (*data cells filters*) | Un filtro = expresión de fila + columnas incluidas o excluidas, concedido como si fuera una tabla |
| Encontrar PII | Macie (S3), Glue sensitive data detection, Comprehend | Macie para escanear buckets; Glue para detectar y enmascarar dentro de un ETL |
| Compartir entre cuentas | Lake Formation + RAM, DataZone / SageMaker Catalog | Data mesh: cada dominio publica sus productos de datos |
| Cifrado | SSE-S3, **SSE-KMS** | KMS cuando hay que auditar o revocar el uso de la clave; Lake Formation solo necesita que su rol de registro pueda descifrar |

## Qué se usa y por qué

- **Registro del prefijo `datos/` en Lake Formation** con un rol propio y `hybrid_access_enabled = false`: desde ese momento Athena lee esos objetos con **credenciales temporales que emite Lake Formation**. Los usuarios finales **no tienen `s3:GetObject`** sobre los datos: solo `lakeformation:GetDataAccess`.
- **Dos LF-Tags:**

  | Recurso | `dominio` | `confidencialidad` |
  |---|---|---|
  | Base de datos `dea_lab_09_db` | `clientes` | (no aplica) |
  | Tabla `clientes` | (heredado) | `publico` |
  | Columnas `email` y `telefono` | (heredado) | **`pii`** (sobrescribe el de la tabla) |

- **Persona `analista`:** `SELECT` sobre lo que cumpla `dominio=clientes AND confidencialidad=publico`. Ve las 40 filas y **5 columnas**: email y teléfono quedan fuera porque su etiqueta es `pii`. Otra tabla etiquetada `dominio=clientes` mañana se le concede sin tocar permisos.
- **Persona `comercial-madrid`:** filtro de datos `solo_madrid_sin_saldo` (`ciudad = 'Madrid'`, todas las columnas excepto `saldo`). Ve **8 filas** y 6 columnas.
- **IAM solo abre los servicios** (Athena, lectura del catálogo, resultados de Athena); **qué datos** ve cada uno lo decide Lake Formation. Así se separa quién gestiona la plataforma de quién gobierna los datos.
- **`aws_lakeformation_data_lake_settings` no se gestiona aquí:** ese recurso **sustituye** la configuración completa de la cuenta (administradores y permisos por defecto). Aplicarlo desde un laboratorio podría dejar sin acceso a otros equipos o servicios.

## Arquitectura

```
datos/clientes.csv ──► s3://dea-lab-09-…/datos/   (registrado en Lake Formation con el rol dea-lab-09-lf-registro)
                              │ credenciales temporales emitidas por Lake Formation
Catálogo Glue: dea_lab_09_db.clientes ──► LF-Tags: dominio=clientes · confidencialidad=publico · email/telefono=pii
                              │
        ┌─────────────────────┴──────────────────────┐
  rol dea-lab-09-analista                   rol dea-lab-09-comercial-madrid
  SELECT por expresión de tags              SELECT sobre el filtro solo_madrid_sin_saldo
  → 40 filas, sin email ni teléfono         → 8 filas (Madrid), sin saldo
        └──────────── Athena (workgroup dea-lab-09, tope 100 MB) ──┘
```

## Solución

| Fichero | Qué contiene |
|---|---|
| [datos/clientes.csv](datos/clientes.csv) | 40 clientes ficticios (8 por ciudad, 5 ciudades) con email, teléfono y saldo |
| [terraform/main.tf](terraform/main.tf) | Bucket, registro en Lake Formation, base de datos y tabla, LF-Tags y su asignación, workgroup, dos roles de persona, permisos por tags y filtro de datos |

### Paso 0: ser administrador de Lake Formation (decisión de la cuenta)

Lake Formation solo deja crear LF-Tags, registrar ubicaciones y conceder permisos a sus **administradores**. Añadirse es un cambio de gobierno de la cuenta: hazlo desde la consola (Lake Formation > Administrative roles and tasks > Data lake administrators > *Add*), **sin quitar** los administradores que ya existan, y quítate al terminar.

### Despliegue y prueba

```powershell
cd terraform
terraform init
terraform apply

# Por defecto, el grupo IAM_ALLOWED_PRINCIPALS tiene acceso a las tablas nuevas (compatibilidad con IAM).
# Retíralo para que solo mande Lake Formation:
aws lakeformation revoke-permissions --region eu-north-1 `
  --principal DataLakePrincipalIdentifier=IAM_ALLOWED_PRINCIPALS `
  --resource '{\"Table\":{\"DatabaseName\":\"dea_lab_09_db\",\"Name\":\"clientes\"}}' --permissions ALL

# Prueba como cada persona (asume el rol y lanza la misma consulta):
aws sts assume-role --role-arn arn:aws:iam::<ACCOUNT_ID>:role/dea-lab-09-analista --role-session-name prueba
aws athena start-query-execution --work-group dea-lab-09 --query-string "SELECT * FROM dea_lab_09_db.clientes LIMIT 50"
```

## Resultados (validación del 8-dic-2026)

Proceso: añadir el rol de trabajo como administrador de Lake Formation **conservando** el administrador y los permisos por defecto existentes, `terraform apply` (25 recursos en 21 s), retirar `IAM_ALLOWED_PRINCIPALS` de la base de datos y la tabla, y lanzar la misma consulta con cada rol (`sts assume-role` + Athena). Después, `terraform destroy` (8 s) y restaurar la configuración de Lake Formation, verificada idéntica a la original.

| Rol | `SELECT *` | Columnas visibles | `SELECT email` | Leer el CSV directamente en S3 |
|---|---|---|---|---|
| Administrador | 40 filas, 5 ciudades | las 7 | ✅ | ✅ |
| `dea-lab-09-analista` | **40 filas**, 5 ciudades | **5**: sin `email` ni `telefono` | ❌ `COLUMN_NOT_FOUND: Column 'email' cannot be resolved or requester is not authorized…` | ❌ `403 Forbidden` |
| `dea-lab-09-comercial-madrid` | **8 filas**, solo Madrid | **6**: sin `saldo` | ✅ (su filtro solo excluye `saldo`) | ❌ `403 Forbidden` |

- **La misma consulta devuelve datos distintos según quién la lanza**, sin vistas ni copias de la tabla: Lake Formation recorta filas y columnas antes de que Athena las vea.
- **El `SELECT *` no falla** para el analista: simplemente no incluye las columnas PII. Solo falla si las pide por nombre, y el error no confirma si la columna existe.
- **Sin permisos S3 sobre los datos**, los dos roles leen la tabla gracias a las credenciales que emite Lake Formation, y no pueden saltarse el control yendo al bucket.
- **Paso imprescindible:** sin retirar `IAM_ALLOWED_PRINCIPALS`, los permisos por defecto de la cuenta (`ALL` para ese grupo en bases de datos y tablas nuevas) dejarían el acceso en manos de IAM y los filtros no tendrían efecto.

## Ejercicios propuestos

1. Añade una tabla `ventas` con `dominio=ventas` y comprueba que el analista no la ve; cámbiale la etiqueta a `clientes` y ya la ve, sin tocar sus permisos.
2. Activa Macie sobre el bucket y compara lo que detecta con las columnas que etiquetaste a mano como `pii`.
3. Cifra el bucket con una clave KMS propia y da `kms:Decrypt` al rol de registro: los usuarios siguen sin necesitar permisos de KMS.
4. Comparte la base de datos con otra cuenta mediante LF-Tags y AWS RAM (patrón *data mesh*).
5. Busca en CloudTrail los eventos `GetDataAccess` de Lake Formation y localiza qué rol leyó la tabla.

## Conceptos DEA-C01

- Lake Formation: registro de ubicaciones, administradores, permisos sobre catálogo y datos, `IAM_ALLOWED_PRINCIPALS`, modo híbrido.
- Control de acceso basado en etiquetas (LF-TBAC), filtros de fila, columna y celda, *named resources* frente a tags.
- Clasificación de datos y PII: Macie, Glue sensitive data detection, enmascaramiento.
- Compartición entre cuentas (RAM), data mesh, DataZone / SageMaker Catalog; auditoría con CloudTrail.

## Limpieza

```powershell
terraform destroy   # y quítate como administrador de Lake Formation si te añadiste en el paso 0
```
