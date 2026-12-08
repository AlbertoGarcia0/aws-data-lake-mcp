data "aws_caller_identity" "actual" {}

locals {
  cuenta  = data.aws_caller_identity.actual.account_id
  bucket  = "${var.prefijo}-${local.cuenta}-eun1"
  funcion = "${var.prefijo}-archivador"
}

# ---------------------------------------------------------------- DynamoDB: tabla única con GSI, TTL, PITR y stream
resource "aws_dynamodb_table" "tienda" {
  name         = "${var.prefijo}-tienda"
  billing_mode = "PAY_PER_REQUEST" # bajo demanda: sin capacidad que dimensionar, pago por petición
  hash_key     = "PK"
  range_key    = "SK"

  attribute {
    name = "PK"
    type = "S"
  }
  attribute {
    name = "SK"
    type = "S"
  }
  attribute {
    name = "GSI1PK"
    type = "S"
  }
  attribute {
    name = "GSI1SK"
    type = "S"
  }

  global_secondary_index {
    name = "GSI1"
    key_schema {
      attribute_name = "GSI1PK"
      key_type       = "HASH"
    }
    key_schema {
      attribute_name = "GSI1SK"
      key_type       = "RANGE"
    }
    projection_type    = "INCLUDE" # solo lo que necesita la pantalla de operaciones: el índice ocupa y cuesta menos
    non_key_attributes = ["pedido_id", "importe", "PK"]
  }

  ttl {
    attribute_name = "expira" # epoch en segundos; DynamoDB borra el item gratis (sin consumir WCU)
    enabled        = true
  }

  point_in_time_recovery {
    enabled = true # restauración a cualquier segundo de los últimos 35 días; requisito de la exportación a S3
  }

  stream_enabled   = true
  stream_view_type = "NEW_AND_OLD_IMAGES"

  server_side_encryption {
    enabled = true # clave gestionada por AWS (aws/dynamodb)
  }

  deletion_protection_enabled = false # laboratorio; en producción, true
}

# ---------------------------------------------------------------- S3 (zona raw del lake)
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

# ---------------------------------------------------------------- Lambda que archiva el stream en S3
resource "aws_sqs_queue" "dlq" {
  name                      = "${var.prefijo}-archivador-dlq"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}

data "archive_file" "archivador" {
  type        = "zip"
  source_file = "${path.module}/../lambda/archivador.py"
  output_path = "${path.module}/build/archivador.zip"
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
  name = "stream-s3-sqs-logs"
  role = aws_iam_role.lambda.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["dynamodb:DescribeStream", "dynamodb:GetRecords", "dynamodb:GetShardIterator", "dynamodb:ListStreams"]
        Resource = aws_dynamodb_table.tienda.stream_arn
      },
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.datos.arn}/raw/dynamodb_cdc/*" },
      { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.dlq.arn },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.lambda.arn}:*" },
    ]
  })
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${local.funcion}"
  retention_in_days = 7
}

resource "aws_lambda_function" "archivador" {
  function_name    = local.funcion
  role             = aws_iam_role.lambda.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "archivador.handler"
  filename         = data.archive_file.archivador.output_path
  source_code_hash = data.archive_file.archivador.output_base64sha256
  memory_size      = 256
  timeout          = 30
  environment {
    variables = { BUCKET = aws_s3_bucket.datos.id }
  }
  depends_on = [aws_cloudwatch_log_group.lambda]
}

resource "aws_lambda_event_source_mapping" "stream" {
  event_source_arn                   = aws_dynamodb_table.tienda.stream_arn
  function_name                      = aws_lambda_function.archivador.arn
  starting_position                  = "TRIM_HORIZON" # desde lo más antiguo retenido (24 h): no se pierde nada
  batch_size                         = 100
  maximum_batching_window_in_seconds = 10 # menos ficheros pequeños en S3
  bisect_batch_on_function_error     = true
  maximum_retry_attempts             = 3
  maximum_record_age_in_seconds      = 3600

  destination_config {
    on_failure { destination_arn = aws_sqs_queue.dlq.arn }
  }

  depends_on = [aws_iam_role_policy.lambda]
}
