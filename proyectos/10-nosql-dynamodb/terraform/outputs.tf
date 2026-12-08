output "tabla" {
  value = aws_dynamodb_table.tienda.name
}

output "bucket" {
  value = aws_s3_bucket.datos.id
}
