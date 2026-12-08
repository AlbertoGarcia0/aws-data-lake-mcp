variable "region" {
  description = "Región del proyecto (única permitida)"
  type        = string
  default     = "eu-north-1"
}

variable "prefijo" {
  description = "Prefijo de todos los recursos"
  type        = string
  default     = "dea-lab-04"
}

variable "email_alertas" {
  description = "Email que recibe los avisos de ficheros rechazados (vacío = sin suscripción)"
  type        = string
  default     = ""
}

variable "max_pct_erroneas" {
  description = "Porcentaje máximo de filas erróneas para aceptar un fichero"
  type        = number
  default     = 10
}
