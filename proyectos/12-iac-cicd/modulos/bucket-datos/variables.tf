variable "nombre" {
  description = "Nombre global del bucket"
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.nombre))
    error_message = "Nombre de bucket S3 no válido (minúsculas, números, puntos y guiones; 3-63 caracteres)."
  }
}

variable "kms_key_arn" {
  description = "Clave KMS propia (SSE-KMS). null = SSE-S3"
  type        = string
  default     = null
}

variable "versionado" {
  description = "Activar el versionado (recomendado para estado de Terraform y datos raw)"
  type        = bool
  default     = false
}

variable "expiracion_por_prefijo" {
  description = "Días de vida por prefijo, por ejemplo { \"landing/\" = 7, \"athena-results/\" = 30 }"
  type        = map(number)
  default     = {}
}

variable "forzar_borrado" {
  description = "Permite destruir el bucket con objetos dentro (solo laboratorios)"
  type        = bool
  default     = false
}
