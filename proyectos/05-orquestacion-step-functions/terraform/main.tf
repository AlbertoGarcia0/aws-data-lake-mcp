data "aws_caller_identity" "actual" {}

locals {
  cuenta  = data.aws_caller_identity.actual.account_id
  bucket  = "${var.prefijo}-${local.cuenta}-eun1"
  db      = replace("${var.prefijo}_db", "-", "_")
  crawler = "${var.prefijo}-raw-crawler"
  job     = "${var.prefijo}-etl-ventas"
  ruleset = "${var.prefijo}-processed-rules"
}

# ---------------------------------------------------------------- S3 y datos de ejemplo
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

resource "aws_s3_object" "ventas" {
  bucket = aws_s3_bucket.datos.id
  key    = "raw/ventas/ventas.csv"
  source = "${path.module}/../datos/ventas.csv"
  etag   = filemd5("${path.module}/../datos/ventas.csv")
}

# Reutiliza el script del proyecto 01: un mismo job, ahora orquestado
resource "aws_s3_object" "script_etl" {
  bucket = aws_s3_bucket.datos.id
  key    = "scripts/glue_job_ventas.py"
  source = "${path.module}/../../01-data-lake-serverless/04_etl/glue_job_ventas.py"
  etag   = filemd5("${path.module}/../../01-data-lake-serverless/04_etl/glue_job_ventas.py")
}

# ---------------------------------------------------------------- Glue
resource "aws_iam_role" "glue" {
  name = "${var.prefijo}-glue-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "glue.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.cuenta } }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "glue_servicio" {
  role       = aws_iam_role.glue.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSGlueServiceRole"
}

resource "aws_iam_role_policy" "glue_s3" {
  name = "s3-solo-este-bucket"
  role = aws_iam_role.glue.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3:ListBucket"], Resource = aws_s3_bucket.datos.arn },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.datos.arn}/*" },
    ]
  })
}

resource "aws_glue_catalog_database" "lab" {
  name = local.db
}

resource "aws_glue_crawler" "raw" {
  name          = local.crawler
  role          = aws_iam_role.glue.arn
  database_name = aws_glue_catalog_database.lab.name
  table_prefix  = "raw_"
  s3_target { path = "s3://${aws_s3_bucket.datos.id}/raw/ventas/" }
  schema_change_policy {
    update_behavior = "UPDATE_IN_DATABASE"
    delete_behavior = "LOG"
  }
  depends_on = [aws_iam_role_policy.glue_s3, aws_iam_role_policy_attachment.glue_servicio]
}

resource "aws_glue_job" "etl" {
  name              = local.job
  role_arn          = aws_iam_role.glue.arn
  glue_version      = "5.0"
  worker_type       = "G.1X"
  number_of_workers = 2
  execution_class   = "FLEX"
  timeout           = 10
  max_retries       = 0
  command {
    name            = "glueetl"
    script_location = "s3://${aws_s3_bucket.datos.id}/${aws_s3_object.script_etl.key}"
    python_version  = "3"
  }
  default_arguments = {
    "--DATABASE"            = local.db
    "--SOURCE_TABLE"        = "raw_ventas"
    "--TARGET_TABLE"        = "processed_ventas"
    "--TARGET_PATH"         = "s3://${aws_s3_bucket.datos.id}/processed/ventas/"
    "--job-bookmark-option" = "job-bookmark-disable"
    "--TempDir"             = "s3://${aws_s3_bucket.datos.id}/glue-temp/"
    "--job-language"        = "python"
  }
}

resource "aws_glue_data_quality_ruleset" "processed" {
  name    = local.ruleset
  ruleset = file("${path.module}/../reglas_processed.dqdl")
}

# ---------------------------------------------------------------- Avisos
resource "aws_sns_topic" "pipeline" {
  name = "${var.prefijo}-pipeline"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.email_alertas == "" ? 0 : 1
  topic_arn = aws_sns_topic.pipeline.arn
  protocol  = "email"
  endpoint  = var.email_alertas
}

# ---------------------------------------------------------------- Step Functions
resource "aws_cloudwatch_log_group" "sfn" {
  name              = "/aws/vendedlogs/states/${var.prefijo}-pipeline"
  retention_in_days = 7
}

resource "aws_iam_role" "sfn" {
  name = "${var.prefijo}-sfn-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "states.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.cuenta } }
    }]
  })
}

resource "aws_iam_role_policy" "sfn" {
  name = "minimo-privilegio"
  role = aws_iam_role.sfn.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "Crawler", Effect = "Allow", Action = ["glue:StartCrawler", "glue:GetCrawler"],
      Resource = "arn:aws:glue:${var.region}:${local.cuenta}:crawler/${local.crawler}" },
      { Sid = "Job", Effect = "Allow", Action = ["glue:StartJobRun", "glue:GetJobRun", "glue:GetJobRuns", "glue:BatchStopJobRun"],
      Resource = "arn:aws:glue:${var.region}:${local.cuenta}:job/${local.job}" },
      { Sid = "DataQuality", Effect = "Allow",
        Action = ["glue:StartDataQualityRulesetEvaluationRun", "glue:GetDataQualityRulesetEvaluationRun",
        "glue:GetDataQualityResult", "glue:GetDataQualityRuleset", "glue:GetTable", "glue:GetDatabase"],
      Resource = "*" }, # las ejecuciones y resultados de DQ no admiten ARN concretos
      { Sid = "PasarRolGlue", Effect = "Allow", Action = "iam:PassRole", Resource = aws_iam_role.glue.arn,
      Condition = { StringEquals = { "iam:PassedToService" = "glue.amazonaws.com" } } },
      { Sid = "Avisar", Effect = "Allow", Action = "sns:Publish", Resource = aws_sns_topic.pipeline.arn },
      { Sid = "LogsEntrega", Effect = "Allow",
        Action = ["logs:CreateLogDelivery", "logs:GetLogDelivery", "logs:UpdateLogDelivery", "logs:DeleteLogDelivery",
        "logs:ListLogDeliveries", "logs:PutResourcePolicy", "logs:DescribeResourcePolicies", "logs:DescribeLogGroups"],
      Resource = "*" }, # requisito documentado de Step Functions para escribir en CloudWatch Logs
    ]
  })
}

resource "aws_sfn_state_machine" "pipeline" {
  name     = "${var.prefijo}-pipeline"
  role_arn = aws_iam_role.sfn.arn
  type     = "STANDARD" # .sync, exactamente una vez, 90 días de historial
  definition = templatefile("${path.module}/../pipeline.asl.json", {
    crawler   = local.crawler
    job       = local.job
    database  = local.db
    ruleset   = local.ruleset
    glue_role = aws_iam_role.glue.arn
    topic     = aws_sns_topic.pipeline.arn
    umbral    = var.umbral_calidad
  })
  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
    include_execution_data = false # no volcar entradas/salidas a los logs
    level                  = "ERROR"
  }
  depends_on = [aws_iam_role_policy.sfn]
}

# ---------------------------------------------------------------- Programación diaria (desactivada por defecto)
resource "aws_iam_role" "scheduler" {
  name = "${var.prefijo}-scheduler-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.cuenta } }
    }]
  })
}

resource "aws_iam_role_policy" "scheduler" {
  name = "iniciar-pipeline"
  role = aws_iam_role.scheduler.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "states:StartExecution", Resource = aws_sfn_state_machine.pipeline.arn }]
  })
}

resource "aws_scheduler_schedule" "diario" {
  name                         = "${var.prefijo}-diario"
  state                        = var.programacion_activa ? "ENABLED" : "DISABLED"
  schedule_expression          = "cron(0 6 * * ? *)"
  schedule_expression_timezone = "Europe/Madrid"
  flexible_time_window { mode = "OFF" }
  target {
    arn      = aws_sfn_state_machine.pipeline.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ origen = "scheduler" })
    retry_policy { maximum_retry_attempts = 0 }
  }
}

# ---------------------------------------------------------------- Alarma
resource "aws_cloudwatch_metric_alarm" "ejecuciones_fallidas" {
  alarm_name          = "${var.prefijo}-pipeline-fallido"
  namespace           = "AWS/States"
  metric_name         = "ExecutionsFailed"
  dimensions          = { StateMachineArn = aws_sfn_state_machine.pipeline.arn }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.pipeline.arn]
}
