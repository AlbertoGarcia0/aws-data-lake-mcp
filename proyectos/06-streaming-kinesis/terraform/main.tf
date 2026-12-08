data "aws_caller_identity" "actual" {}

locals {
  cuenta  = data.aws_caller_identity.actual.account_id
  bucket  = "${var.prefijo}-${local.cuenta}-eun1"
  stream  = "${var.prefijo}-pagos"
  funcion = "${var.prefijo}-detector"
  base    = replace("${var.prefijo}_db", "-", "_") # Glue no admite guiones en nombres de base de datos
}

# ---------------------------------------------------------------- Kinesis Data Streams
resource "aws_kinesis_stream" "pagos" {
  name             = local.stream
  retention_period = 24 # horas: el mínimo; ampliarlo (hasta 365 días) cuesta por GB-mes
  encryption_type  = "KMS"
  kms_key_id       = "alias/aws/kinesis"

  stream_mode_details {
    stream_mode = "ON_DEMAND" # sin elegir shards: escala solo, pago por GB y hora de stream
  }
}

# ---------------------------------------------------------------- S3 (tabla Iceberg + errores de Firehose)
resource "aws_s3_bucket" "datos" {
  bucket        = local.bucket
  force_destroy = true # laboratorio: permite terraform destroy con objetos dentro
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

# ---------------------------------------------------------------- Glue Data Catalog: tabla Iceberg destino
resource "aws_glue_catalog_database" "lab" {
  name = local.base
}

resource "aws_glue_catalog_table" "pagos" {
  name          = "pagos"
  database_name = aws_glue_catalog_database.lab.name
  table_type    = "EXTERNAL_TABLE"

  open_table_format_input {
    iceberg_input {
      metadata_operation = "CREATE"
      version            = "2" # v2 = admite borrados por igualdad, necesarios para los upserts
    }
  }

  storage_descriptor {
    location = "s3://${aws_s3_bucket.datos.id}/iceberg/pagos"
    columns {
      name = "pago_id"
      type = "string"
    }
    columns {
      name = "cliente_id"
      type = "string"
    }
    columns {
      name = "importe"
      type = "double"
    }
    columns {
      name = "moneda"
      type = "string"
    }
    columns {
      name = "canal"
      type = "string"
    }
    columns {
      name = "ts"
      type = "string" # ISO 8601; se convierte con from_iso8601_timestamp() al consultar
    }
  }
}

# ---------------------------------------------------------------- Firehose: Kinesis → Iceberg (sin código)
resource "aws_iam_role" "firehose" {
  name = "${var.prefijo}-firehose-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "firehose.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.cuenta } }
    }]
  })
}

resource "aws_iam_role_policy" "firehose" {
  name = "kinesis-glue-s3-logs"
  role = aws_iam_role.firehose.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "LeerStream"
        Effect   = "Allow"
        Action   = ["kinesis:DescribeStream", "kinesis:DescribeStreamSummary", "kinesis:GetShardIterator", "kinesis:GetRecords", "kinesis:ListShards"]
        Resource = aws_kinesis_stream.pagos.arn
      },
      {
        Sid    = "CatalogoIceberg"
        Effect = "Allow"
        Action = ["glue:GetTable", "glue:GetDatabase", "glue:UpdateTable"]
        Resource = [
          "arn:aws:glue:${var.region}:${local.cuenta}:catalog",
          aws_glue_catalog_database.lab.arn,
          "arn:aws:glue:${var.region}:${local.cuenta}:table/${aws_glue_catalog_database.lab.name}/*",
        ]
      },
      {
        Sid      = "EscribirS3"
        Effect   = "Allow"
        Action   = ["s3:AbortMultipartUpload", "s3:GetBucketLocation", "s3:GetObject", "s3:ListBucket", "s3:ListBucketMultipartUploads", "s3:PutObject", "s3:DeleteObject"]
        Resource = [aws_s3_bucket.datos.arn, "${aws_s3_bucket.datos.arn}/*"]
      },
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = "logs:PutLogEvents"
        Resource = "${aws_cloudwatch_log_group.firehose.arn}:*"
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "firehose" {
  name              = "/aws/kinesisfirehose/${var.prefijo}-a-iceberg"
  retention_in_days = 7
}

resource "aws_cloudwatch_log_stream" "firehose" {
  name           = "DestinationDelivery"
  log_group_name = aws_cloudwatch_log_group.firehose.name
}

resource "aws_kinesis_firehose_delivery_stream" "iceberg" {
  name        = "${var.prefijo}-a-iceberg"
  destination = "iceberg"

  kinesis_source_configuration {
    kinesis_stream_arn = aws_kinesis_stream.pagos.arn
    role_arn           = aws_iam_role.firehose.arn
  }

  iceberg_configuration {
    role_arn           = aws_iam_role.firehose.arn
    catalog_arn        = "arn:aws:glue:${var.region}:${local.cuenta}:catalog"
    buffering_size     = 64
    buffering_interval = var.buffer_segundos
    retry_duration     = 300

    destination_table_configuration {
      database_name = aws_glue_catalog_database.lab.name
      table_name    = aws_glue_catalog_table.pagos.name
      unique_keys   = ["pago_id"] # con operation = update (abajo): un reintento sobrescribe en vez de duplicar
    }

    # Sin operación, Firehose hace "insert" aunque haya unique_keys: hay que pedir "update" (upsert) con JQ
    processing_configuration {
      enabled = true
      processors {
        type = "MetadataExtraction"
        parameters {
          parameter_name  = "MetadataExtractionQuery"
          parameter_value = "{destinationDatabaseName: \"${aws_glue_catalog_database.lab.name}\", destinationTableName: \"${aws_glue_catalog_table.pagos.name}\", operation: \"update\"}"
        }
        parameters {
          parameter_name  = "JsonParsingEngine"
          parameter_value = "JQ-1.6"
        }
      }
    }

    s3_configuration {
      role_arn            = aws_iam_role.firehose.arn
      bucket_arn          = aws_s3_bucket.datos.arn
      error_output_prefix = "errores-firehose/"
    }

    cloudwatch_logging_options {
      enabled         = true
      log_group_name  = aws_cloudwatch_log_group.firehose.name
      log_stream_name = aws_cloudwatch_log_stream.firehose.name
    }
  }

  depends_on = [aws_iam_role_policy.firehose]
}

# ---------------------------------------------------------------- SNS (avisos) + SQS (DLQ del consumidor)
resource "aws_sns_topic" "alertas" {
  name = "${var.prefijo}-pagos-sospechosos"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.email_alertas == "" ? 0 : 1
  topic_arn = aws_sns_topic.alertas.arn
  protocol  = "email"
  endpoint  = var.email_alertas
}

resource "aws_sqs_queue" "dlq" {
  name                      = "${var.prefijo}-detector-dlq"
  message_retention_seconds = 1209600 # 14 días para investigar
  sqs_managed_sse_enabled   = true
}

# ---------------------------------------------------------------- Lambda consumidora
data "archive_file" "detector" {
  type        = "zip"
  source_file = "${path.module}/../lambda/detector.py"
  output_path = "${path.module}/build/detector.zip"
}

resource "aws_iam_role" "lambda" {
  name = "${local.funcion}-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.cuenta } }
    }]
  })
}

resource "aws_iam_role_policy" "lambda" {
  name = "kinesis-sns-sqs-logs"
  role = aws_iam_role.lambda.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "LeerStream"
        Effect   = "Allow"
        Action   = ["kinesis:DescribeStream", "kinesis:DescribeStreamSummary", "kinesis:GetShardIterator", "kinesis:GetRecords", "kinesis:ListShards", "kinesis:ListStreams"]
        Resource = aws_kinesis_stream.pagos.arn
      },
      { Sid = "Avisar", Effect = "Allow", Action = "sns:Publish", Resource = aws_sns_topic.alertas.arn },
      { Sid = "Dlq", Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.dlq.arn },
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.lambda.arn}:*"
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${local.funcion}"
  retention_in_days = 7
}

resource "aws_lambda_function" "detector" {
  function_name    = local.funcion
  role             = aws_iam_role.lambda.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "detector.handler"
  filename         = data.archive_file.detector.output_path
  source_code_hash = data.archive_file.detector.output_base64sha256
  memory_size      = 256
  timeout          = 30
  environment {
    variables = { TOPIC_ARN = aws_sns_topic.alertas.arn, UMBRAL = tostring(var.umbral_importe) }
  }
  depends_on = [aws_cloudwatch_log_group.lambda]
}

resource "aws_lambda_event_source_mapping" "kinesis" {
  event_source_arn                   = aws_kinesis_stream.pagos.arn
  function_name                      = aws_lambda_function.detector.arn
  starting_position                  = "LATEST"
  batch_size                         = 100
  maximum_batching_window_in_seconds = 5 # junta hasta 5 s de registros: menos invocaciones
  parallelization_factor             = 1 # hasta 10 lotes concurrentes por shard (mantiene el orden por clave)
  bisect_batch_on_function_error     = true
  maximum_retry_attempts             = 3 # sin límite (-1) un registro venenoso bloquea el shard 24 h
  maximum_record_age_in_seconds      = 3600
  function_response_types            = ["ReportBatchItemFailures"]

  destination_config {
    on_failure { destination_arn = aws_sqs_queue.dlq.arn }
  }

  depends_on = [aws_iam_role_policy.lambda]
}

# ---------------------------------------------------------------- Alarmas
resource "aws_cloudwatch_metric_alarm" "retraso" {
  alarm_name          = "${var.prefijo}-consumidor-retrasado"
  alarm_description   = "La Lambda va más de 1 minuto por detrás del stream"
  namespace           = "AWS/Lambda"
  metric_name         = "IteratorAge"
  dimensions          = { FunctionName = aws_lambda_function.detector.function_name }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 5
  threshold           = 60000
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

resource "aws_cloudwatch_metric_alarm" "dlq" {
  alarm_name          = "${var.prefijo}-detector-dlq-con-mensajes"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.dlq.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}
