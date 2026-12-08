data "aws_caller_identity" "actual" {}

locals {
  cuenta = data.aws_caller_identity.actual.account_id
}

# ---------------------------------------------------------------- Un único topic para todas las alertas
resource "aws_sns_topic" "alertas" {
  name = "${var.prefijo}-alertas"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.email_alertas == "" ? 0 : 1
  topic_arn = aws_sns_topic.alertas.arn
  protocol  = "email"
  endpoint  = var.email_alertas
}

# Quién puede publicar: EventBridge (solo estas reglas), Budgets y Cost Anomaly Detection (solo esta cuenta)
resource "aws_sns_topic_policy" "alertas" {
  arn = aws_sns_topic.alertas.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EventBridge"
        Effect    = "Allow"
        Principal = { Service = "events.amazonaws.com" }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.alertas.arn
        Condition = { ArnLike = { "aws:SourceArn" = "arn:aws:events:${var.region}:${local.cuenta}:rule/${var.prefijo}-*" } }
      },
      {
        Sid       = "BudgetsYAnomalias"
        Effect    = "Allow"
        Principal = { Service = ["budgets.amazonaws.com", "costalerts.amazonaws.com"] }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.alertas.arn
        Condition = { StringEquals = { "aws:SourceAccount" = local.cuenta } }
      },
    ]
  })
}

# ---------------------------------------------------------------- Coste: presupuesto + detección de anomalías
resource "aws_budgets_budget" "mensual" {
  name         = "${var.prefijo}-mensual"
  budget_type  = "COST"
  limit_amount = tostring(var.presupuesto_mensual_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 80
    threshold_type            = "PERCENTAGE"
    notification_type         = "ACTUAL" # ya se ha gastado el 80 %
    subscriber_sns_topic_arns = [aws_sns_topic.alertas.arn]
  }

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    notification_type         = "FORECASTED" # la previsión de fin de mes supera el presupuesto: aviso ANTES de gastarlo
    subscriber_sns_topic_arns = [aws_sns_topic.alertas.arn]
  }

  depends_on = [aws_sns_topic_policy.alertas]
}

resource "aws_ce_anomaly_monitor" "servicios" {
  name              = "${var.prefijo}-por-servicio"
  monitor_type      = "DIMENSIONAL"
  monitor_dimension = "SERVICE" # aprende el gasto normal de cada servicio y marca lo que se sale
}

resource "aws_ce_anomaly_subscription" "inmediata" {
  name             = "${var.prefijo}-anomalias"
  frequency        = "IMMEDIATE" # IMMEDIATE solo admite SNS como destino
  monitor_arn_list = [aws_ce_anomaly_monitor.servicios.arn]

  subscriber {
    type    = "SNS"
    address = aws_sns_topic.alertas.arn
  }

  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = [tostring(var.umbral_anomalia_usd)]
    }
  }

  depends_on = [aws_sns_topic_policy.alertas]
}

# ---------------------------------------------------------------- Fallos de pipelines: EventBridge → SNS con mensaje legible
locals {
  reglas = {
    glue-job-fallido = {
      descripcion = "Un job de Glue termina en FAILED, TIMEOUT o ERROR"
      patron = {
        source      = ["aws.glue"]
        detail-type = ["Glue Job State Change"]
        detail      = { state = ["FAILED", "TIMEOUT", "ERROR"] }
      }
      rutas   = { nombre = "$.detail.jobName", estado = "$.detail.state", motivo = "$.detail.message" }
      mensaje = "\"Glue job <nombre> terminó en <estado>: <motivo>\""
    }
    glue-crawler-fallido = {
      descripcion = "Un crawler de Glue falla"
      patron = {
        source      = ["aws.glue"]
        detail-type = ["Glue Crawler State Change"]
        detail      = { state = ["Failed"] }
      }
      rutas   = { nombre = "$.detail.crawlerName", estado = "$.detail.state", motivo = "$.detail.errorMessage" }
      mensaje = "\"Crawler <nombre> terminó en <estado>: <motivo>\""
    }
    stepfunctions-fallida = {
      descripcion = "Una ejecución de Step Functions falla, agota el tiempo o se aborta"
      patron = {
        source      = ["aws.states"]
        detail-type = ["Step Functions Execution Status Change"]
        detail      = { status = ["FAILED", "TIMED_OUT", "ABORTED"] }
      }
      rutas   = { nombre = "$.detail.name", estado = "$.detail.status", motivo = "$.detail.stateMachineArn" }
      mensaje = "\"Ejecución <nombre> terminó en <estado> (máquina <motivo>)\""
    }
    athena-fallida = {
      descripcion = "Una consulta de Athena falla"
      patron = {
        source      = ["aws.athena"]
        detail-type = ["Athena Query State Change"]
        detail      = { currentState = ["FAILED"] }
      }
      rutas   = { nombre = "$.detail.queryExecutionId", estado = "$.detail.currentState", motivo = "$.detail.workgroupName" }
      mensaje = "\"Consulta Athena <nombre> en <estado> (workgroup <motivo>)\""
    }
  }
}

resource "aws_cloudwatch_event_rule" "fallos" {
  for_each      = local.reglas
  name          = "${var.prefijo}-${each.key}"
  description   = each.value.descripcion
  event_pattern = jsonencode(each.value.patron)
}

resource "aws_cloudwatch_event_target" "fallos" {
  for_each = local.reglas
  rule     = aws_cloudwatch_event_rule.fallos[each.key].name
  arn      = aws_sns_topic.alertas.arn

  input_transformer {
    input_paths    = each.value.rutas
    input_template = each.value.mensaje
  }

  retry_policy {
    maximum_retry_attempts       = 3
    maximum_event_age_in_seconds = 3600
  }
}

# ---------------------------------------------------------------- Canario: máquina de estados que falla a propósito para probar la cadena
resource "aws_iam_role" "canario" {
  name = "${var.prefijo}-canario-role"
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

resource "aws_sfn_state_machine" "canario" {
  name     = "${var.prefijo}-canario"
  role_arn = aws_iam_role.canario.arn
  type     = "STANDARD"
  definition = jsonencode({
    Comment       = "Falla siempre: sirve para comprobar que las alertas llegan"
    QueryLanguage = "JSONata"
    StartAt       = "Fallar"
    States = {
      Fallar = { Type = "Fail", Error = "CanarioError", Cause = "Fallo provocado para probar EventBridge y SNS" }
    }
  })
}

# ---------------------------------------------------------------- Dashboard único para todos los proyectos dea-lab
# SEARCH() encuentra solo las métricas que existan con "dea-lab" en el nombre: sirve aunque cambien los proyectos
locals {
  widgets = [
    ["Lambda: errores", "SEARCH('{AWS/Lambda,FunctionName} dea-lab MetricName=\"Errors\"', 'Sum', 300)"],
    ["Lambda: retraso del stream (IteratorAge, ms)", "SEARCH('{AWS/Lambda,FunctionName} dea-lab MetricName=\"IteratorAge\"', 'Maximum', 300)"],
    ["Step Functions: ejecuciones fallidas", "SEARCH('{AWS/States,StateMachineArn} dea-lab MetricName=\"ExecutionsFailed\"', 'Sum', 300)"],
    ["Mensajes en DLQ", "SEARCH('{AWS/SQS,QueueName} dea-lab dlq MetricName=\"ApproximateNumberOfMessagesVisible\"', 'Maximum', 300)"],
    ["DynamoDB: WCU consumidas", "SEARCH('{AWS/DynamoDB,TableName} dea-lab MetricName=\"ConsumedWriteCapacityUnits\"', 'Sum', 300)"],
    ["Athena: bytes procesados", "SEARCH('{AWS/Athena,QueryState,QueryType,WorkGroup} dea-lab MetricName=\"ProcessedBytes\"', 'Sum', 300)"],
  ]
}

resource "aws_cloudwatch_dashboard" "datos" {
  dashboard_name = "${var.prefijo}-pipelines"
  dashboard_body = jsonencode({
    widgets = [for i, w in local.widgets : {
      type   = "metric"
      x      = (i % 2) * 12
      y      = floor(i / 2) * 6
      width  = 12
      height = 6
      properties = {
        title   = w[0]
        region  = var.region
        view    = "timeSeries"
        stat    = "Sum"
        period  = 300
        metrics = [[{ expression = w[1], id = "e${i}", label = "" }]]
      }
    }]
  })
}

# ---------------------------------------------------------------- Consultas guardadas de Logs Insights
resource "aws_cloudwatch_query_definition" "lambda_errores" {
  name            = "${var.prefijo}/lambda-errores-recientes"
  log_group_names = []
  query_string    = <<-EOT
    fields @timestamp, @log, @message
    | filter @message like /(?i)(error|exception|traceback)/
    | sort @timestamp desc
    | limit 50
  EOT
}

resource "aws_cloudwatch_query_definition" "lambda_rendimiento" {
  name            = "${var.prefijo}/lambda-duracion-memoria-arranques"
  log_group_names = []
  query_string    = <<-EOT
    filter @type = "REPORT"
    | stats count(*) as invocaciones,
            avg(@duration) as ms_medio, pct(@duration, 95) as ms_p95,
            max(@maxMemoryUsed / 1000 / 1000) as mb_max, max(@memorySize / 1000 / 1000) as mb_asignados,
            sum(ispresent(@initDuration)) as arranques_en_frio
      by @log
  EOT
}
