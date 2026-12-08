# Prompts para construir el laboratorio con el AWS MCP

Plantillas para Claude Code con el AWS MCP Server configurado (ver el [README principal](../../../README.md#configuración)). Ábrelo dentro de la carpeta del repo, para que cargue `CLAUDE.md` con las reglas de región y coste.

Cada prompt sigue la misma estructura, que es lo que hace que el agente sea rápido **y** seguro:

1. **Qué construir**, con nombres concretos (bucket, rol, job), para que todo se pueda identificar y borrar.
2. **Cómo medirlo**: el dato que debe devolver el agente (bytes escaneados, DPU-segundos, filas).
3. **Límite de coste**: la opción más barata y lo que no debe quedarse ejecutándose.
4. **Dónde guardarlo**: el script que queda en el repo para poder repetirlo sin el agente.

Las plantillas son genéricas: cambia la región y los nombres por los tuyos.

---

## 0. Antes de empezar

```
Comprueba con el AWS MCP qué cuenta y región tengo activas y en qué plan estoy
(aws freetier get-account-plan-state). No crees nada todavía.
```

## 1. Ingesta (S3)

```
Genera un CSV de ventas de unas 1.000 filas con semilla fija y suciedad a propósito
(duplicados, cantidades nulas o negativas, categorías con espacios y minúsculas).
Crea el bucket dea-lab-<cuenta>-eun1 en eu-north-1: privado, SSE-S3 y etiqueta
Project=dea-lab. Sube el CSV a raw/ventas/. Guarda el código en
01_ingesta/generar_y_subir_ventas.py y dime cuántas filas sucias de cada tipo hay.
```

## 2. Catálogo (IAM, Glue Data Catalog y Crawler)

```
Crea el rol dea-lab-glue-role con AWSGlueServiceRole y una política inline que solo
dé acceso a mi bucket, con aws:SourceAccount en la confianza. Crea la base de datos
dea_lab y un crawler de raw/ventas/ sin programación. Ejecútalo una vez y enséñame
el esquema que ha inferido. Explícame por qué fecha sale como string.
Código en 02_catalogo/.
```

## 3. Consulta (Athena con control de coste)

```
Crea el workgroup dea-lab con la salida forzada a s3://<bucket>/athena-results/,
cifrado y un límite de 100 MB por consulta. Lanza 3 consultas de negocio sobre
raw_ventas (ventas por categoría, top 5 productos, evolución mensual) y devuélveme
DataScannedInBytes de cada una. Código en 03_athena/.
```

## 4. ETL (Glue PySpark a Parquet particionado)

```
Crea un Glue Job PySpark (Glue 5.0, 2 workers G.1X, clase FLEX, MaxRetries=0,
Timeout=10) que limpie raw_ventas, tipe fecha como date, añada importe y escriba
Parquet Snappy particionado por anio/mes en processed/ventas/, registrando la tabla
con enableUpdateCatalog (sin un segundo crawler). Que sea idempotente.
Lánzalo, dime filas leídas, escritas y descartadas, y los DPU-segundos.
Después repite las 3 consultas de Athena sobre processed y compara los bytes escaneados.
```

## 5. Calidad (Glue Data Quality con cuarentena)

```
Escribe un ruleset DQDL para raw_ventas (completitud, valores > 0, categorías válidas,
duplicados) y evalúalo sobre el Data Catalog. Después crea un job con el patrón
estandarizar → validar → enrutar: las filas que fallen van a quarantine/ventas/ con
la regla que han incumplido, y si superan el 10 % el job falla.
Dame la puntuación, las filas en cuarentena y el porcentaje.
```

## 6. Formato de tabla (Apache Iceberg)

```
En Athena, crea una tabla Iceberg de ventas particionada por month(fecha) y enséñame
con SQL qué aporta frente a Parquet sin formato de tabla: UPDATE/DELETE, MERGE,
time travel y evolución del esquema. Guarda el SQL en 06_iceberg/.
```

## 7. Optimización de Spark y streaming

```
Crea un job que demuestre con planes de ejecución reales (explain): poda de
particiones frente a pushdown, broadcast frente a sort-merge join, skew con salting
y repartition frente a coalesce. Kinesis está bloqueado en mi plan, así que simula
streaming con Structured Streaming sobre JSON en S3, con checkpoint, watermark,
dropDuplicatesWithinWatermark y trigger availableNow. Ejecútalo dos veces y
demuéstrame que la segunda solo procesa lo nuevo.
```

## 99. Limpieza

```
Lista todos los recursos con la etiqueta Project=dea-lab o el prefijo dea-lab
(incluidos los log groups de Glue) y dime qué cuesta mantener cada uno.
No borres nada hasta que yo confirme.
```

---

## Qué funciona mejor

- **Pide siempre el número.** "Dime los bytes escaneados" convierte una demo en una medición.
- **Pon los nombres tú.** Con nombres fijos y una etiqueta común, la limpieza es un único script.
- **Pide primero el plan y después la ejecución** en todo lo que cree IAM o pueda costar dinero.
- **Exige el script.** Lo que hace el agente debe quedar en el repo; si no, no se puede repetir ni revisar.
