variable "region" {
  description = "Región del proyecto (única permitida)"
  type        = string
  default     = "eu-north-1"
}

variable "prefijo" {
  description = "Prefijo de todos los recursos"
  type        = string
  default     = "dea-lab-07"
}

variable "mi_ip_cidr" {
  description = "Tu IP pública en formato x.x.x.x/32: la única que puede conectarse a PostgreSQL para lanzar los cambios"
  type        = string
}

variable "crear_rol_dms_vpc" {
  description = "DMS exige un rol de cuenta llamado dms-vpc-role. Pon false si ya existe en tu cuenta"
  type        = bool
  default     = true
}

variable "iniciar_replicacion" {
  description = "false en el primer apply; true cuando las tablas del origen ya existen y tienen la carga inicial"
  type        = bool
  default     = false
}
