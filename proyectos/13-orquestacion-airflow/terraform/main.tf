data "aws_caller_identity" "actual" {}

locals {
  cuenta     = data.aws_caller_identity.actual.account_id
  bucket     = "${var.prefijo}-${local.cuenta}-eun1"
  base_datos = replace("${var.prefijo}_lake", "-", "_")
  csv        = "${path.module}/../../05-orquestacion-step-functions/datos/ventas.csv"
  log_group  = "/aws/mwaa-serverless/${var.prefijo}"
}

# ---------------------------------------------------------------- S3: landing, curated, resultados de Athena y definición del workflow
resource "aws_s3_bucket" "datos" {
  bucket        = local.bucket
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "datos" {
  bucket                  = aws_s3_bucket.datos.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "datos" {
  bucket = aws_s3_bucket.datos.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_policy" "solo_tls" {
  bucket = aws_s3_bucket.datos.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenegarSinTLS"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.datos.arn, "${aws_s3_bucket.datos.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.datos]
}

# El fichero del día que espera el sensor (mismo CSV que los proyectos 05 y 08)
resource "aws_s3_object" "ventas" {
  bucket = aws_s3_bucket.datos.id
  key    = "landing/ventas/fecha_carga=${var.fecha_carga}/ventas.csv"
  source = local.csv
  etag   = filemd5(local.csv)
}

# La definición YAML del workflow, renderizada con los nombres reales
resource "aws_s3_object" "workflow" {
  bucket = aws_s3_bucket.datos.id
  key    = "workflows/ventas_diarias.yaml"
  content = templatefile("${path.module}/../workflow/ventas_diarias.yaml.tftpl", {
    bucket     = aws_s3_bucket.datos.id
    base_datos = aws_glue_catalog_database.lake.name
    workgroup  = aws_athena_workgroup.etl.name
    topic_arn  = aws_sns_topic.avisos.arn
  })
  content_type = "application/yaml"
}

# ---------------------------------------------------------------- Catálogo y Athena
resource "aws_glue_catalog_database" "lake" {
  name = local.base_datos # las tablas las crea el propio workflow (CREATE ... IF NOT EXISTS)
}

resource "aws_athena_workgroup" "etl" {
  name          = "${var.prefijo}-etl"
  force_destroy = true
  configuration {
    enforce_workgroup_configuration    = true
    bytes_scanned_cutoff_per_query     = 104857600 # 100 MB: freno de coste por consulta
    publish_cloudwatch_metrics_enabled = true
    engine_version { selected_engine_version = "Athena engine version 3" }
    result_configuration {
      output_location = "s3://${aws_s3_bucket.datos.id}/athena-results/"
      encryption_configuration { encryption_option = "SSE_S3" }
    }
  }
}

# ---------------------------------------------------------------- Avisos y logs
resource "aws_sns_topic" "avisos" {
  name              = "${var.prefijo}-avisos"
  kms_master_key_id = "alias/aws/sns"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.email_alertas == "" ? 0 : 1
  topic_arn = aws_sns_topic.avisos.arn
  protocol  = "email"
  endpoint  = var.email_alertas
}

resource "aws_cloudwatch_log_group" "workflow" {
  name              = local.log_group
  retention_in_days = 7
}

# ---------------------------------------------------------------- Rol de ejecución (uno por workflow)
resource "aws_iam_role" "workflow" {
  name = "${var.prefijo}-workflow-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "airflow-serverless.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.cuenta } }
    }]
  })
}

resource "aws_iam_role_policy" "workflow" {
  name = "s3-athena-glue-sns-logs"
  role = aws_iam_role.workflow.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "Listar", Effect = "Allow", Action = ["s3:ListBucket", "s3:GetBucketLocation"], Resource = aws_s3_bucket.datos.arn },
      { Sid = "LeerLanding", Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.datos.arn}/landing/*" },
      {
        Sid      = "EscribirCuratedYResultados"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
        Resource = ["${aws_s3_bucket.datos.arn}/curated/*", "${aws_s3_bucket.datos.arn}/athena-results/*"]
      },
      {
        Sid      = "Athena"
        Effect   = "Allow"
        Action   = ["athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults", "athena:StopQueryExecution", "athena:GetWorkGroup"]
        Resource = aws_athena_workgroup.etl.arn
      },
      {
        Sid    = "Catalogo"
        Effect = "Allow"
        Action = ["glue:GetDatabase", "glue:GetTable", "glue:GetTables", "glue:CreateTable", "glue:UpdateTable", "glue:GetPartitions"]
        Resource = [
          "arn:aws:glue:${var.region}:${local.cuenta}:catalog",
          aws_glue_catalog_database.lake.arn,
          "arn:aws:glue:${var.region}:${local.cuenta}:table/${aws_glue_catalog_database.lake.name}/*",
        ]
      },
      { Sid = "Avisar", Effect = "Allow", Action = "sns:Publish", Resource = aws_sns_topic.avisos.arn },
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams", "logs:GetLogEvents"]
        Resource = ["${aws_cloudwatch_log_group.workflow.arn}", "${aws_cloudwatch_log_group.workflow.arn}:*"]
      },
    ]
  })
}
