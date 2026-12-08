data "aws_caller_identity" "actual" {}

locals {
  bucket  = "${var.prefijo}-${data.aws_caller_identity.actual.account_id}-eun1"
  funcion = "${var.prefijo}-validador"
}

# ---------------------------------------------------------------- S3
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

resource "aws_s3_bucket_lifecycle_configuration" "datos" {
  bucket = aws_s3_bucket.datos.id
  rule {
    id     = "landing-7-dias"
    status = "Enabled"
    filter { prefix = "landing/" }
    expiration { days = 7 } # lo que no se procesó en 7 días se descarta
  }
  rule {
    id     = "cuarentena-30-dias"
    status = "Enabled"
    filter { prefix = "quarantine/" }
    expiration { days = 30 }
  }
}

# Envía TODOS los eventos del bucket a EventBridge (el filtrado se hace en la regla)
resource "aws_s3_bucket_notification" "eventbridge" {
  bucket      = aws_s3_bucket.datos.id
  eventbridge = true
}

# ---------------------------------------------------------------- Avisos
resource "aws_sns_topic" "rechazos" {
  name = "${var.prefijo}-rechazos"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.email_alertas == "" ? 0 : 1
  topic_arn = aws_sns_topic.rechazos.arn
  protocol  = "email"
  endpoint  = var.email_alertas # hay que confirmar el email que envía AWS
}

# Cola de mensajes fallidos: eventos que la Lambda no pudo procesar tras los reintentos
resource "aws_sqs_queue" "dlq" {
  name                      = "${var.prefijo}-dlq"
  message_retention_seconds = 1209600 # 14 días
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue_policy" "dlq" {
  queue_url = aws_sqs_queue.dlq.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "events.amazonaws.com" }
      Action    = "sqs:SendMessage"
      Resource  = aws_sqs_queue.dlq.arn
      Condition = { ArnEquals = { "aws:SourceArn" = aws_cloudwatch_event_rule.fichero_nuevo.arn } }
    }]
  })
}

# ---------------------------------------------------------------- Lambda
data "archive_file" "validador" {
  type        = "zip"
  source_file = "${path.module}/../lambda/validador.py"
  output_path = "${path.module}/build/validador.zip"
}

resource "aws_cloudwatch_log_group" "validador" {
  name              = "/aws/lambda/${local.funcion}"
  retention_in_days = 7
}

resource "aws_iam_role" "validador" {
  name = "${local.funcion}-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "validador" {
  name = "minimo-privilegio"
  role = aws_iam_role.validador.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "Logs", Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"],
      Resource = "${aws_cloudwatch_log_group.validador.arn}:*" },
      { Sid = "LeerYBorrarLanding", Effect = "Allow", Action = ["s3:GetObject", "s3:DeleteObject"],
      Resource = "${aws_s3_bucket.datos.arn}/landing/*" },
      { Sid = "EscribirDestinos", Effect = "Allow", Action = ["s3:PutObject"],
      Resource = ["${aws_s3_bucket.datos.arn}/raw/*", "${aws_s3_bucket.datos.arn}/quarantine/*"] },
      { Sid = "ListarParaNoSuchKey", Effect = "Allow", Action = ["s3:ListBucket"],
      Resource = aws_s3_bucket.datos.arn },
      { Sid = "Avisar", Effect = "Allow", Action = ["sns:Publish"], Resource = aws_sns_topic.rechazos.arn },
    ]
  })
}

resource "aws_lambda_function" "validador" {
  function_name    = local.funcion
  role             = aws_iam_role.validador.arn
  runtime          = "python3.13"
  architectures    = ["arm64"] # Graviton: ~20 % más barato que x86
  handler          = "validador.handler"
  filename         = data.archive_file.validador.output_path
  source_code_hash = data.archive_file.validador.output_base64sha256
  memory_size      = 256
  timeout          = 60
  environment {
    variables = {
      TOPIC_ARN        = aws_sns_topic.rechazos.arn
      MAX_PCT_ERRONEAS = tostring(var.max_pct_erroneas)
    }
  }
  depends_on = [aws_cloudwatch_log_group.validador, aws_iam_role_policy.validador]
}

# ---------------------------------------------------------------- EventBridge
resource "aws_cloudwatch_event_rule" "fichero_nuevo" {
  name        = "${var.prefijo}-fichero-nuevo"
  description = "Ficheros nuevos en landing/ventas/ del bucket del proyecto 04"
  event_pattern = jsonencode({
    source        = ["aws.s3"]
    "detail-type" = ["Object Created"]
    detail = {
      bucket = { name = [aws_s3_bucket.datos.id] }
      object = { key = [{ prefix = "landing/ventas/" }] }
    }
  })
}

resource "aws_cloudwatch_event_target" "validador" {
  rule = aws_cloudwatch_event_rule.fichero_nuevo.name
  arn  = aws_lambda_function.validador.arn
  retry_policy {
    maximum_retry_attempts       = 2
    maximum_event_age_in_seconds = 3600
  }
  dead_letter_config { arn = aws_sqs_queue.dlq.arn }
}

resource "aws_lambda_permission" "eventbridge" {
  statement_id  = "PermitirEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.validador.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.fichero_nuevo.arn
}

# ---------------------------------------------------------------- Alarmas
resource "aws_cloudwatch_metric_alarm" "errores_lambda" {
  alarm_name          = "${local.funcion}-errores"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.validador.function_name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.rechazos.arn]
}

resource "aws_cloudwatch_metric_alarm" "mensajes_dlq" {
  alarm_name          = "${var.prefijo}-dlq-con-mensajes"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.dlq.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.rechazos.arn]
}
