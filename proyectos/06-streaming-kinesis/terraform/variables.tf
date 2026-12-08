variable "region" {
  description = "Región del proyecto (única permitida)"
  type        = string
  default     = "eu-north-1"
}

variable "prefijo" {
  description = "Prefijo de todos los recursos"
  type        = string
  default     = "dea-lab-06"
}

variable "email_alertas" {
  description = "Email que recibe los avisos de pagos sospechosos (vacío = sin suscripción)"
  type        = string
  default     = ""
}

variable "umbral_importe" {
  description = "Importe (EUR) a partir del cual un pago se considera sospechoso"
  type        = number
  default     = 500
}

variable "buffer_segundos" {
  description = "Cada cuánto escribe Firehose en Iceberg (60-900 s). Menos = más fresco pero más ficheros pequeños"
  type        = number
  default     = 60
}
