variable "region" {
  description = "Región del proyecto (única permitida)"
  type        = string
  default     = "eu-north-1"
}

variable "prefijo" {
  description = "Prefijo de todos los recursos"
  type        = string
  default     = "dea-lab-14"
}

variable "modelo_embeddings" {
  description = "Modelo de embeddings (bajo demanda en eu-north-1). Debe coincidir con la dimensión del índice"
  type        = string
  default     = "amazon.titan-embed-text-v2:0"
}

variable "dimension" {
  description = "Dimensión de los vectores: Titan Text Embeddings v2 admite 256, 512 o 1024"
  type        = number
  default     = 1024
}

variable "tokens_por_fragmento" {
  description = "Tamaño máximo de cada fragmento (chunk) en tokens"
  type        = number
  default     = 300
}
