variable "region" {
  type    = string
  default = "eu-north-1"
}

variable "prefijo" {
  type    = string
  default = "dea-lab-05"
}

variable "email_alertas" {
  description = "Email para avisos de éxito y fallo del pipeline (vacío = sin suscripción)"
  type        = string
  default     = ""
}

variable "umbral_calidad" {
  description = "Puntuación mínima de Glue Data Quality (0-1) para dar el pipeline por bueno"
  type        = number
  default     = 1
}

variable "programacion_activa" {
  description = "Activa la ejecución diaria con EventBridge Scheduler (false = solo manual)"
  type        = bool
  default     = false
}
