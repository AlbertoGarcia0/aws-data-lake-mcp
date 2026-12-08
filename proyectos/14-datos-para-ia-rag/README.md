# 14 · Datos para IA: RAG con Bedrock Knowledge Bases y S3 Vectors

> **Estado:** 📝 código + infraestructura validada en AWS el 8-dic-2026 (la ingesta y las consultas no se pudieron ejecutar: la cuenta tiene cuota 0 de inferencia bajo demanda en Bedrock; ver Resultados) · **Coste si se ejecuta:** céntimos (embeddings por token al ingerir, generación por token al preguntar; S3 Vectors cobra almacenamiento y consultas, sin servidores encendidos) · **IaC:** Terraform

## El problema

Un asistente que responda preguntas sobre la documentación interna ("¿cómo deduplicamos en Iceberg?", "¿qué parámetro necesita DMS?") no puede depender de lo que el modelo memorizó: tiene que **buscar** en los documentos de la empresa y responder **citándolos**. Eso es RAG (*Retrieval-Augmented Generation*), y para un equipo de datos es otro pipeline: ingerir documentos, trocearlos, convertirlos en vectores, guardarlos e indexarlos, mantenerlos al día y medir la calidad de lo que se recupera.

El corpus de este proyecto es **la propia documentación del laboratorio**: los README de los proyectos 00 a 13.

## Herramientas y opciones

| Pieza | Opciones en AWS | Cuándo elegir cada una |
|---|---|---|
| Orquestar RAG | **Bedrock Knowledge Bases** (gestionado), código propio (LangChain, LlamaIndex) | KB: ingesta, troceado, embeddings, búsqueda y citas sin código. Propio: control fino del pipeline |
| Almacén vectorial | **S3 Vectors**, OpenSearch Serverless, Aurora PostgreSQL (pgvector), Neptune Analytics, MongoDB Atlas, Pinecone, Redis | S3 Vectors: el más barato, sin capacidad que pagar, latencia de cientos de ms; ideal para RAG con pocas consultas por segundo. OpenSearch: búsqueda híbrida (palabras + vectores), miles de consultas por segundo. pgvector: si ya tienes Aurora y quieres SQL + vectores |
| Embeddings | **Titan Text Embeddings v2**, Cohere Embed, Nova Multimodal Embeddings | Titan v2: barato, 256/512/1024 dimensiones, multilingüe. Cohere: mejor en algunas búsquedas multilingües |
| Troceado (*chunking*) | **Tamaño fijo con solape**, jerárquico, semántico, sin trocear, función Lambda propia | Fijo: simple y predecible. Jerárquico: documentos largos con secciones. Semántico: corta por cambios de tema (más caro al ingerir) |
| Generación | Nova, Claude, Llama, Mistral… | El modelo más barato que responda bien a tus preguntas de evaluación |

## Qué se usa y por qué

- **Knowledge Base gestionada**: ingesta incremental (solo procesa lo que cambió en S3), citas con el documento de origen y filtros por metadatos, sin escribir el pipeline.
- **S3 Vectors** como almacén: un bucket vectorial y un índice `lab-docs` de 1024 dimensiones con distancia coseno. Sin clúster ni capacidad mínima: para un asistente interno con pocas consultas es la opción más barata. Lo que **no** se puede cambiar después de crear el índice: dimensión, métrica y claves de metadatos no filtrables.
- **Claves no filtrables** `AMAZON_BEDROCK_TEXT` y `AMAZON_BEDROCK_METADATA`: el texto de cada fragmento supera los 2 KB de metadatos filtrables de S3 Vectors, así que se declaran al crear el índice.
- **Metadatos por documento** (`<doc>.md.metadata.json` con `proyecto` y `carpeta`): permiten filtrar la búsqueda ("solo el proyecto 07") y saber de qué proyecto sale cada cita.
- **Troceado de 300 tokens con 20 % de solape**: los README tienen secciones cortas; fragmentos pequeños dan citas precisas y el solape evita cortar una idea por la mitad.
- **Titan Text Embeddings v2 y Nova Lite**: los dos están disponibles bajo demanda en eu-north-1 y son de los más baratos.
- **Evaluación de la recuperación** ([rag/preguntas_eval.json](rag/preguntas_eval.json)): 8 preguntas con el proyecto que debería salir. `consultar.py --evaluar` calcula el acierto en el top-k y el MRR. Sin esto, cambiar el troceado o el modelo es ir a ciegas.
- **Seguridad**: el rol de la KB solo puede invocar el modelo de embeddings, leer `docs/` y operar sobre **su** índice; la confianza exige `aws:SourceAccount` y `aws:SourceArn` de una knowledge base de la cuenta. Bucket privado, cifrado y solo TLS.

## Arquitectura

```
README.md de los proyectos 00-13 ──terraform──► s3://dea-lab-14-…/docs/<proyecto>.md (+ .metadata.json)
                                                        │ StartIngestionJob (incremental)
                                                        ▼
                         Bedrock Knowledge Base dea-lab-14-lab-docs
                           troceado 300 tokens / 20 % ─► Titan Text Embeddings v2 (1024 dim)
                                                        │ PutVectors
                                                        ▼
                         S3 Vectors: bucket dea-lab-14-vectores-…, índice lab-docs (coseno)

consultar.py ── Retrieve (búsqueda + filtro por proyecto) ──────────────┐
             └─ RetrieveAndGenerate ─► fragmentos + pregunta ─► Nova Lite ─► respuesta con citas
```

## Solución

| Fichero | Qué hace |
|---|---|
| [terraform/main.tf](terraform/main.tf) | Bucket con los README y sus metadatos, bucket e índice de S3 Vectors, rol de la KB, Knowledge Base y fuente de datos con troceado fijo (10 recursos + 2 por documento: 36 con 13 documentos) |
| [rag/consultar.py](rag/consultar.py) | `recuperar` (búsqueda semántica con filtro), `responder` (RAG con citas) y `evaluar` (acierto en top-k y MRR) |
| [rag/preguntas_eval.json](rag/preguntas_eval.json) | Conjunto de evaluación: pregunta y proyecto esperado |

```powershell
cd terraform
terraform init
terraform apply
aws bedrock-agent start-ingestion-job --knowledge-base-id <knowledge_base_id> --data-source-id <data_source_id> --region eu-north-1
aws bedrock-agent get-ingestion-job --knowledge-base-id <kb> --data-source-id <ds> --ingestion-job-id <id> --region eu-north-1

cd ..\rag
python consultar.py --kb <knowledge_base_id> --evaluar
python consultar.py --kb <knowledge_base_id> --pregunta "¿Cómo se evita que Firehose duplique filas en Iceberg?"
python consultar.py --kb <knowledge_base_id> --pregunta "¿Qué cuesta?" --solo-recuperar --proyecto 08
```

Si cambias un README: `terraform apply` sube la nueva versión y otro `start-ingestion-job` reprocesa solo ese documento.

## Resultados (validación del 8-dic-2026)

- **Infraestructura:** `terraform apply` creó **34 recursos en 17 s** con 12 documentos (al añadir el README del proyecto 13, +2 objetos). AWS aceptó la combinación completa: índice de S3 Vectors con claves no filtrables, Knowledge Base con almacenamiento `S3_VECTORS` y Titan v2 a 1024 dimensiones, y fuente de datos con troceado fijo. `terraform destroy`: 36 recursos en 12 s.
- **Ingesta: bloqueada.** `StartIngestionJob` devolvió `ValidationException: Knowledge base role … is not able to call specified bedrock embedding model … Too many requests (Status Code: 429)`. Una llamada directa a `InvokeModel` con Titan v2 dio el mismo `ThrottlingException`.
- **Causa:** en Service Quotas, **todas** las cuotas de inferencia bajo demanda de modelos de Bedrock de la cuenta valen **0** (por ejemplo, *On-demand model inference requests per minute for Amazon Nova Lite = 0*); solo los Guardrails tienen cuota. Es una cuenta nueva del plan gratuito dentro de una organización. El 429 no es un pico de tráfico: la cuenta no puede invocar ningún modelo.
- **Lección:** antes de diseñar sobre Bedrock en una cuenta nueva, comprueba las cuotas de los modelos en la región (`aws service-quotas list-service-quotas --service-code bedrock`) y pide el aumento en Service Quotas o al soporte. El mensaje de la KB habla del rol (*is not able to call*), pero la causa real es la cuota.
- **Pendiente de medir** cuando haya cuota: duración y número de fragmentos de la ingesta, acierto top-3 y MRR del conjunto de evaluación, y calidad de las respuestas con citas.

## Ejercicios propuestos

1. Con cuota disponible, ejecuta `--evaluar` con `tokens_por_fragmento` = 150, 300 y 600 y quédate con el que dé mejor MRR.
2. Cambia el troceado a `HIERARCHICAL` o `SEMANTIC` y compara MRR y coste de ingesta.
3. Automatiza la reingesta: un workflow del [proyecto 13](../13-orquestacion-airflow/) o una Lambda que lance `start-ingestion-job` cuando cambie algo en `docs/`.
4. Sustituye S3 Vectors por OpenSearch Serverless con búsqueda híbrida y compara resultados en preguntas con términos exactos (`use_lockfile`, `wal_sender_timeout`).
5. Añade un Guardrail a `RetrieveAndGenerate` que bloquee datos personales en la respuesta.

## Conceptos DEA-C01

- Preparar datos para IA y ML: limpieza, troceado, metadatos y vectorización como pipeline de datos.
- Almacenes vectoriales en AWS (S3 Vectors, OpenSearch, Aurora pgvector) y cuándo usar cada uno.
- Bedrock Knowledge Bases, embeddings y RAG.
- Cuotas de servicio como requisito de diseño; mínimo privilegio para roles de servicio con `aws:SourceArn`.

## Limpieza

```powershell
terraform destroy   # borra la KB, la fuente de datos, el índice y el bucket vectorial, y el bucket de documentos
```
