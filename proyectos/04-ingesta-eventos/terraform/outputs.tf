output "bucket" { value = aws_s3_bucket.datos.id }
output "lambda" { value = aws_lambda_function.validador.function_name }
output "topic_rechazos" { value = aws_sns_topic.rechazos.arn }
output "dlq" { value = aws_sqs_queue.dlq.url }
