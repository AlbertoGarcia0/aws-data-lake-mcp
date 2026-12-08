terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "dea-lab", Proyecto = "05-orquestacion-step-functions", ManagedBy = "terraform" }
  }
}
