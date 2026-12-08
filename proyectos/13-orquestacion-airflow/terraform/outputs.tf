output "bucket" {
  value = aws_s3_bucket.datos.id
}

output "rol_workflow_arn" {
  value = aws_iam_role.workflow.arn
}

output "base_datos" {
  value = aws_glue_catalog_database.lake.name
}

output "workgroup" {
  value = aws_athena_workgroup.etl.name
}

# Entrada para `aws mwaa-serverless create-workflow --cli-input-json file://crear.json`
# (el proveedor hashicorp/aws todavía no tiene recurso para MWAA Serverless)
output "cli_input_crear_workflow" {
  value = jsonencode({
    Name                 = "${var.prefijo}-ventas"
    Description          = "Carga diaria de ventas: S3 landing -> Athena -> Iceberg curated, con control de calidad y aviso SNS"
    RoleArn              = aws_iam_role.workflow.arn
    DefinitionS3Location = { Bucket = aws_s3_bucket.datos.id, ObjectKey = aws_s3_object.workflow.key }
    LoggingConfiguration = { LogGroupName = aws_cloudwatch_log_group.workflow.name }
    Tags                 = { Project = "dea-lab", Proyecto = "13-orquestacion-airflow" }
  })
}
