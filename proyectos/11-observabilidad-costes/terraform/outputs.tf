output "topic_alertas" {
  value = aws_sns_topic.alertas.arn
}

output "dashboard" {
  value = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#dashboards/dashboard/${aws_cloudwatch_dashboard.datos.dashboard_name}"
}

output "canario" {
  value = aws_sfn_state_machine.canario.arn
}
