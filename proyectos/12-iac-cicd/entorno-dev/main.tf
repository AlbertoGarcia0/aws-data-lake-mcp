# Entorno de ejemplo que usa el módulo y guarda el estado en S3.
# terraform init -backend-config="bucket=<salida bucket_estado del bootstrap>"

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "dea-lab/entorno-dev/terraform.tfstate"
    region       = "eu-north-1"
    encrypt      = true
    use_lockfile = true # bloqueo nativo en S3 (Terraform >= 1.10): ya no hace falta una tabla de DynamoDB
  }
}

provider "aws" {
  region = "eu-north-1"
  default_tags {
    tags = { Project = "dea-lab", Proyecto = "12-iac-cicd", Entorno = "dev", ManagedBy = "terraform" }
  }
}

data "aws_caller_identity" "actual" {}

module "lake" {
  source = "../modulos/bucket-datos"
  nombre = "dea-lab-12-dev-${data.aws_caller_identity.actual.account_id}-eun1"
  expiracion_por_prefijo = {
    "landing/"        = 7
    "athena-results/" = 30
  }
  forzar_borrado = true
}

output "bucket_lake" {
  value = module.lake.id
}
