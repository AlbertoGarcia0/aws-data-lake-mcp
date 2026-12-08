output "knowledge_base_id" {
  value = aws_bedrockagent_knowledge_base.lab.id
}

output "data_source_id" {
  value = aws_bedrockagent_data_source.docs.data_source_id
}

output "documentos" {
  value = length(local.documentos)
}
