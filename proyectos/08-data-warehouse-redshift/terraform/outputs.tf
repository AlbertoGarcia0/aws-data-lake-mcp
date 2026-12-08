output "workgroup" {
  value = aws_redshiftserverless_workgroup.dw.workgroup_name
}

output "bucket" {
  value = aws_s3_bucket.datos.id
}

output "rol_redshift" {
  value = aws_iam_role.redshift.arn
}

output "secreto_admin" {
  value = aws_redshiftserverless_namespace.dw.admin_password_secret_arn
}
