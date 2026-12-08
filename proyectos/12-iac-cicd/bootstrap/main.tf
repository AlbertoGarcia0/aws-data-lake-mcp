# Bootstrap: se aplica UNA vez con credenciales de administrador (aws login), con estado local.
# Crea lo que necesitan los demás: el bucket del estado remoto y los roles que asume GitHub Actions por OIDC.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "dea-lab", Proyecto = "12-iac-cicd", ManagedBy = "terraform" }
  }
}

variable "region" {
  type    = string
  default = "eu-north-1"
}

variable "repositorio_github" {
  description = "propietario/repositorio que podrá desplegar, por ejemplo AlbertoGarcia0/aws-data-lake-mcp"
  type        = string
}

data "aws_caller_identity" "actual" {}

# ---------------------------------------------------------------- Estado remoto: bucket versionado + bloqueo nativo (use_lockfile)
module "estado" {
  source     = "../modulos/bucket-datos"
  nombre     = "dea-lab-tfstate-${data.aws_caller_identity.actual.account_id}-eun1"
  versionado = true # recuperar un estado anterior si un apply lo estropea
}

# ---------------------------------------------------------------- OIDC: GitHub obtiene credenciales temporales, sin claves guardadas
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

locals {
  # plan: cualquier pull request (solo lectura). apply: solo la rama main y el entorno "produccion" de GitHub
  roles = {
    plan  = "repo:${var.repositorio_github}:pull_request"
    apply = "repo:${var.repositorio_github}:environment:produccion"
  }
}

resource "aws_iam_role" "github" {
  for_each = local.roles
  name     = "dea-lab-github-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = each.value # sin esto, CUALQUIER repo de GitHub podría asumir el rol
        }
      }
    }]
  })
  max_session_duration = 3600
}

# plan: leer todo y leer/escribir el estado (el plan refresca y bloquea)
resource "aws_iam_role_policy_attachment" "plan_lectura" {
  role       = aws_iam_role.github["plan"].name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "estado" {
  for_each = local.roles
  name     = "estado-terraform"
  role     = aws_iam_role.github[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "s3:ListBucket", Resource = module.estado.arn },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "${module.estado.arn}/*" },
    ]
  })
}

# apply: permisos para lo que despliega este repositorio, limitados a la región y a recursos dea-lab-*
resource "aws_iam_role_policy" "apply" {
  name = "desplegar-dea-lab"
  role = aws_iam_role.github["apply"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "ServiciosDeDatos"
        Effect    = "Allow"
        Action    = ["s3:*", "glue:*", "athena:*", "lambda:*", "events:*", "sns:*", "sqs:*", "states:*", "logs:*", "cloudwatch:*", "dynamodb:*"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:RequestedRegion" = var.region } }
      },
      {
        Sid      = "RolesSoloDeDeaLab"
        Effect   = "Allow"
        Action   = ["iam:CreateRole", "iam:DeleteRole", "iam:GetRole", "iam:TagRole", "iam:UntagRole", "iam:PutRolePolicy", "iam:GetRolePolicy", "iam:DeleteRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:PassRole", "iam:ListInstanceProfilesForRole", "iam:UpdateAssumeRolePolicy"]
        Resource = "arn:aws:iam::${data.aws_caller_identity.actual.account_id}:role/dea-lab-*"
      },
    ]
  })
}

output "bucket_estado" {
  value = module.estado.id
}

output "rol_plan" {
  value = aws_iam_role.github["plan"].arn
}

output "rol_apply" {
  value = aws_iam_role.github["apply"].arn
}
