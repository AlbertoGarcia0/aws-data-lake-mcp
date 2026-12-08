output "postgres_host" {
  value = aws_db_instance.origen.address
}

output "secreto_bd" {
  description = "aws secretsmanager get-secret-value --secret-id <esto> para obtener la contraseña"
  value       = aws_secretsmanager_secret.bd.name
}

output "bucket" {
  value = aws_s3_bucket.datos.id
}
