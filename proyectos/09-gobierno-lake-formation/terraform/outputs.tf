output "rol_analista" {
  value = aws_iam_role.persona["analista"].arn
}

output "rol_comercial_madrid" {
  value = aws_iam_role.persona["comercial-madrid"].arn
}

output "workgroup" {
  value = aws_athena_workgroup.lab.name
}

output "base_de_datos" {
  value = aws_glue_catalog_database.lab.name
}
