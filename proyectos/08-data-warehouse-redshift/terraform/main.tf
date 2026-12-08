data "aws_caller_identity" "actual" {}

data "aws_vpc" "defecto" {
  default = true
}

data "aws_subnets" "defecto" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.defecto.id]
  }
}

locals {
  cuenta = data.aws_caller_identity.actual.account_id
  bucket = "${var.prefijo}-${local.cuenta}-eun1"
}

# ---------------------------------------------------------------- S3: ficheros a cargar y destino de UNLOAD
resource "aws_s3_bucket" "datos" {
  bucket        = local.bucket
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "datos" {
  bucket                  = aws_s3_bucket.datos.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "datos" {
  bucket = aws_s3_bucket.datos.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_policy" "solo_tls" {
  bucket = aws_s3_bucket.datos.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenegarSinTLS"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.datos.arn, "${aws_s3_bucket.datos.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.datos]
}

# Mismo CSV de ventas del proyecto 05 (300 filas con suciedad): el staging las limpia antes del MERGE
resource "aws_s3_object" "ventas" {
  bucket = aws_s3_bucket.datos.id
  key    = "landing/ventas/ventas.csv"
  source = "${path.module}/../../05-orquestacion-step-functions/datos/ventas.csv"
  etag   = filemd5("${path.module}/../../05-orquestacion-step-functions/datos/ventas.csv")
}

# ---------------------------------------------------------------- IAM: rol que Redshift asume para COPY, UNLOAD y Spectrum
resource "aws_iam_role" "redshift" {
  name = "${var.prefijo}-redshift-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = ["redshift.amazonaws.com", "redshift-serverless.amazonaws.com"] }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.cuenta } }
    }]
  })
}

resource "aws_iam_role_policy" "redshift" {
  name = "s3-y-catalogo"
  role = aws_iam_role.redshift.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "Listar", Effect = "Allow", Action = ["s3:ListBucket", "s3:GetBucketLocation"], Resource = aws_s3_bucket.datos.arn },
      { Sid = "LeerYUnload", Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.datos.arn}/*" },
      {
        Sid      = "SpectrumCatalogo"
        Effect   = "Allow"
        Action   = ["glue:GetDatabase", "glue:GetDatabases", "glue:GetTable", "glue:GetTables", "glue:GetPartitions", "glue:CreateDatabase"]
        Resource = "*" # shortcut: limitar a la base de datos de Glue concreta en producción
      },
    ]
  })
}

# ---------------------------------------------------------------- Redshift Serverless
resource "aws_redshiftserverless_namespace" "dw" {
  namespace_name        = "${var.prefijo}-dw"
  db_name               = "dw"
  admin_username        = "dw_admin"
  manage_admin_password = true # la contraseña la genera y rota Redshift en Secrets Manager
  iam_roles             = [aws_iam_role.redshift.arn]
  default_iam_role_arn  = aws_iam_role.redshift.arn # permite COPY … IAM_ROLE default
}

resource "aws_security_group" "dw" {
  name        = "${var.prefijo}-dw"
  description = "Redshift Serverless sin acceso desde Internet"
  vpc_id      = data.aws_vpc.defecto.id
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_redshiftserverless_workgroup" "dw" {
  workgroup_name      = "${var.prefijo}-wg"
  namespace_name      = aws_redshiftserverless_namespace.dw.namespace_name
  base_capacity       = var.rpu_base
  publicly_accessible = false # se consulta desde Query Editor v2, sin abrir puertos
  subnet_ids          = data.aws_subnets.defecto.ids
  security_group_ids  = [aws_security_group.dw.id]

  config_parameter {
    parameter_key   = "max_query_execution_time"
    parameter_value = "600" # ninguna consulta de más de 10 min
  }
}

# Freno de coste: al superar N RPU-hora en el día, el workgroup se desactiva
resource "aws_redshiftserverless_usage_limit" "rpu" {
  resource_arn  = aws_redshiftserverless_workgroup.dw.arn
  usage_type    = "serverless-compute"
  amount        = var.limite_rpu_horas_dia
  period        = "daily"
  breach_action = "deactivate"
}

# ---------------------------------------------------------------- Catálogo para Spectrum (data lake)
resource "aws_glue_catalog_database" "lake" {
  name = replace("${var.prefijo}_lake", "-", "_")
}
