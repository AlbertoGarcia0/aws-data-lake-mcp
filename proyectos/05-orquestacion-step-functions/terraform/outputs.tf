output "bucket" { value = aws_s3_bucket.datos.id }
output "state_machine_arn" { value = aws_sfn_state_machine.pipeline.arn }
output "ejecutar" {
  value = "aws stepfunctions start-execution --state-machine-arn ${aws_sfn_state_machine.pipeline.arn} --region ${var.region}"
}
