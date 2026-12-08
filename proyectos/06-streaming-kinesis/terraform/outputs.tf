output "stream" {
  value = aws_kinesis_stream.pagos.name
}

output "tabla_iceberg" {
  value = "${aws_glue_catalog_database.lab.name}.${aws_glue_catalog_table.pagos.name}"
}

output "comando_productor" {
  value = "python ../productor/productor.py --stream ${aws_kinesis_stream.pagos.name} --segundos 60 --por-segundo 20"
}
