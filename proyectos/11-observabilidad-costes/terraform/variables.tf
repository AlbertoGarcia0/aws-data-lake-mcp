variable "region" {
  description = "Región del proyecto (única permitida)"
  type        = string
  default     = "eu-north-1"
}

variable "prefijo" {
  description = "Prefijo de todos los recursos"
  type        = string
  default     = "dea-lab-11"
}

variable "email_alertas" {
  description = "Email que recibe todas las alertas (vacío = sin suscripción; las alertas quedan en el topic SNS)"
  type        = string
  default     = ""
}

variable "presupuesto_mensual_usd" {
  description = "Presupuesto mensual de la cuenta en USD"
  type        = number
  default     = 5
}

variable "umbral_anomalia_usd" {
  description = "Avisar de una anomalía de coste cuando el impacto supere estos USD"
  type        = number
  default     = 1
}
