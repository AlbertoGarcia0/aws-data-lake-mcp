variable "region" {
  description = "Región del proyecto (única permitida)"
  type        = string
  default     = "eu-north-1"
}

variable "prefijo" {
  description = "Prefijo de todos los recursos"
  type        = string
  default     = "dea-lab-13"
}

variable "fecha_carga" {
  description = "Fecha (YYYY-MM-DD, UTC) de la carga de ejemplo. Debe coincidir con el día en que lanzas la ejecución: el workflow busca landing/ventas/fecha_carga={{ ds }}/"
  type        = string
  validation {
    condition     = can(regex("^\\d{4}-\\d{2}-\\d{2}$", var.fecha_carga))
    error_message = "Formato YYYY-MM-DD."
  }
}

variable "email_alertas" {
  description = "Email que recibe el aviso del workflow (opcional; hay que confirmar la suscripción)"
  type        = string
  default     = ""
}
