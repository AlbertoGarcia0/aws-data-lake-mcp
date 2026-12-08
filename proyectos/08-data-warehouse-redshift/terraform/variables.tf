variable "region" {
  description = "Región del proyecto (única permitida)"
  type        = string
  default     = "eu-north-1"
}

variable "prefijo" {
  description = "Prefijo de todos los recursos"
  type        = string
  default     = "dea-lab-08"
}

variable "rpu_base" {
  description = "Capacidad base de Redshift Serverless en RPU (mínimo 8 en la mayoría de regiones)"
  type        = number
  default     = 8
}

variable "limite_rpu_horas_dia" {
  description = "Tope diario de RPU-hora: al superarlo, el workgroup se desactiva (freno de coste)"
  type        = number
  default     = 2
}
