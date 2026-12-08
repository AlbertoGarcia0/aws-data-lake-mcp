data "aws_caller_identity" "actual" {}

locals {
  cuenta         = data.aws_caller_identity.actual.account_id
  bucket         = "${var.prefijo}-${local.cuenta}-eun1"
  raiz_proyectos = "${path.module}/../.."
  readmes        = fileset(local.raiz_proyectos, "*/README.md") # el corpus: la documentación de este laboratorio
  modelo_emb_arn = "arn:aws:bedrock:${var.region}::foundation-model/${var.modelo_embeddings}"
  documentos     = { for f in local.readmes : dirname(f) => f }
}

# ---------------------------------------------------------------- S3: documentos fuente (+ metadatos para filtrar)
resource "aws_s3_bucket" "docs" {
  bucket        = local.bucket
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "docs" {
  bucket                  = aws_s3_bucket.docs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "docs" {
  bucket = aws_s3_bucket.docs.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_policy" "solo_tls" {
  bucket = aws_s3_bucket.docs.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenegarSinTLS"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.docs.arn, "${aws_s3_bucket.docs.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.docs]
}

resource "aws_s3_object" "doc" {
  for_each     = local.documentos
  bucket       = aws_s3_bucket.docs.id
  key          = "docs/${each.key}.md"
  source       = "${local.raiz_proyectos}/${each.value}"
  etag         = filemd5("${local.raiz_proyectos}/${each.value}")
  content_type = "text/markdown"
}

# Metadatos por documento: Bedrock los guarda en cada fragmento y permiten filtrar (p. ej. solo el proyecto 07)
resource "aws_s3_object" "doc_metadatos" {
  for_each = local.documentos
  bucket   = aws_s3_bucket.docs.id
  key      = "docs/${each.key}.md.metadata.json"
  content = jsonencode({
    metadataAttributes = { proyecto = substr(each.key, 0, 2), carpeta = each.key }
  })
  content_type = "application/json"
}

# ---------------------------------------------------------------- S3 Vectors: almacén vectorial sin servidores que mantener
resource "aws_s3vectors_vector_bucket" "vectores" {
  vector_bucket_name = "${var.prefijo}-vectores-${local.cuenta}"
  force_destroy      = true
}

resource "aws_s3vectors_index" "docs" {
  vector_bucket_name = aws_s3vectors_vector_bucket.vectores.vector_bucket_name
  index_name         = "lab-docs"
  data_type          = "float32"
  dimension          = var.dimension # inmutable: debe coincidir con el modelo de embeddings
  distance_metric    = "cosine"      # la recomendada para Titan Text Embeddings v2 (vectores normalizados)
  metadata_configuration {
    # El texto del fragmento y los metadatos internos de Bedrock ocupan más de los 2 KB filtrables:
    # se declaran no filtrables (solo se puede hacer al crear el índice)
    non_filterable_metadata_keys = ["AMAZON_BEDROCK_TEXT", "AMAZON_BEDROCK_METADATA"]
  }
}

# ---------------------------------------------------------------- Rol de la Knowledge Base
resource "aws_iam_role" "kb" {
  name = "${var.prefijo}-kb-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "bedrock.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = local.cuenta }
        ArnLike      = { "aws:SourceArn" = "arn:aws:bedrock:${var.region}:${local.cuenta}:knowledge-base/*" }
      }
    }]
  })
}

resource "aws_iam_role_policy" "kb" {
  name = "embeddings-s3-vectores"
  role = aws_iam_role.kb.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "Embeddings", Effect = "Allow", Action = "bedrock:InvokeModel", Resource = local.modelo_emb_arn },
      { Sid = "ListarDocs", Effect = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.docs.arn, Condition = { StringLike = { "s3:prefix" = ["docs/*"] } } },
      { Sid = "LeerDocs", Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.docs.arn}/docs/*" },
      {
        Sid      = "Vectores"
        Effect   = "Allow"
        Action   = ["s3vectors:GetIndex", "s3vectors:PutVectors", "s3vectors:GetVectors", "s3vectors:DeleteVectors", "s3vectors:QueryVectors"]
        Resource = aws_s3vectors_index.docs.index_arn
      },
    ]
  })
}

# ---------------------------------------------------------------- Knowledge Base y fuente de datos
resource "aws_bedrockagent_knowledge_base" "lab" {
  name     = "${var.prefijo}-lab-docs"
  role_arn = aws_iam_role.kb.arn

  knowledge_base_configuration {
    type = "VECTOR"
    vector_knowledge_base_configuration {
      embedding_model_arn = local.modelo_emb_arn
      embedding_model_configuration {
        bedrock_embedding_model_configuration {
          dimensions          = var.dimension
          embedding_data_type = "FLOAT32"
        }
      }
    }
  }

  storage_configuration {
    type = "S3_VECTORS"
    s3_vectors_configuration {
      index_arn = aws_s3vectors_index.docs.index_arn
    }
  }

  depends_on = [aws_iam_role_policy.kb] # Bedrock valida los permisos del rol al crear la KB
}

resource "aws_bedrockagent_data_source" "docs" {
  name              = "readmes-laboratorio"
  knowledge_base_id = aws_bedrockagent_knowledge_base.lab.id

  data_source_configuration {
    type = "S3"
    s3_configuration {
      bucket_arn         = aws_s3_bucket.docs.arn
      inclusion_prefixes = ["docs/"]
    }
  }

  vector_ingestion_configuration {
    chunking_configuration {
      chunking_strategy = "FIXED_SIZE"
      fixed_size_chunking_configuration {
        max_tokens         = var.tokens_por_fragmento
        overlap_percentage = 20 # contexto compartido entre fragmentos vecinos
      }
    }
  }
}
