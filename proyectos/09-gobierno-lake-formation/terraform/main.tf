# Requisito: quien ejecuta Terraform debe ser administrador de Lake Formation (ver README, paso 0).
# No se gestiona aws_lakeformation_data_lake_settings aquí: ese recurso REEMPLAZA la configuración
# de toda la cuenta (administradores, permisos por defecto) y podría dejar fuera a otros equipos.

data "aws_caller_identity" "actual" {}

locals {
  cuenta = data.aws_caller_identity.actual.account_id
  bucket = "${var.prefijo}-${local.cuenta}-eun1"
  base   = replace("${var.prefijo}_db", "-", "_")
}

# ---------------------------------------------------------------- S3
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

resource "aws_s3_object" "clientes" {
  bucket = aws_s3_bucket.datos.id
  key    = "datos/clientes/clientes.csv"
  source = "${path.module}/../datos/clientes.csv"
  etag   = filemd5("${path.module}/../datos/clientes.csv")
}

# ---------------------------------------------------------------- Registro del prefijo en Lake Formation
# A partir de aquí, Athena/Glue/EMR leen datos/ con credenciales que emite Lake Formation,
# no con los permisos S3 del usuario: el usuario final NO necesita s3:GetObject sobre los datos.
resource "aws_iam_role" "registro" {
  name = "${var.prefijo}-lf-registro"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lakeformation.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.cuenta } }
    }]
  })
}

resource "aws_iam_role_policy" "registro" {
  name = "s3-prefijo-datos"
  role = aws_iam_role.registro.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.datos.arn}/datos/*" },
      { Effect = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.datos.arn },
    ]
  })
}

resource "aws_lakeformation_resource" "datos" {
  arn                   = "${aws_s3_bucket.datos.arn}/datos"
  role_arn              = aws_iam_role.registro.arn
  hybrid_access_enabled = false # solo Lake Formation decide el acceso a este prefijo
  depends_on            = [aws_iam_role_policy.registro]
}

# ---------------------------------------------------------------- Catálogo
resource "aws_glue_catalog_database" "lab" {
  name = local.base
}

resource "aws_glue_catalog_table" "clientes" {
  name          = "clientes"
  database_name = aws_glue_catalog_database.lab.name
  table_type    = "EXTERNAL_TABLE"
  parameters    = { classification = "csv", "skip.header.line.count" = "1" }

  storage_descriptor {
    location      = "s3://${aws_s3_bucket.datos.id}/datos/clientes/"
    input_format  = "org.apache.hadoop.mapred.TextInputFormat"
    output_format = "org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat"
    ser_de_info {
      serialization_library = "org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe"
      parameters            = { "field.delim" = "," }
    }
    columns {
      name = "cliente_id"
      type = "int"
    }
    columns {
      name = "nombre"
      type = "string"
    }
    columns {
      name = "email"
      type = "string"
    }
    columns {
      name = "telefono"
      type = "string"
    }
    columns {
      name = "ciudad"
      type = "string"
    }
    columns {
      name = "segmento"
      type = "string"
    }
    columns {
      name = "saldo"
      type = "double"
    }
  }
}

# ---------------------------------------------------------------- LF-Tags: clasificación en vez de permisos tabla a tabla
resource "aws_lakeformation_lf_tag" "confidencialidad" {
  key    = "confidencialidad"
  values = ["publico", "pii"]
}

resource "aws_lakeformation_lf_tag" "dominio" {
  key    = "dominio"
  values = ["clientes", "ventas"]
}

resource "aws_lakeformation_resource_lf_tags" "base" {
  database {
    name = aws_glue_catalog_database.lab.name
  }
  lf_tag {
    key   = aws_lakeformation_lf_tag.dominio.key
    value = "clientes"
  }
}

resource "aws_lakeformation_resource_lf_tags" "tabla" {
  table {
    database_name = aws_glue_catalog_database.lab.name
    name          = aws_glue_catalog_table.clientes.name
  }
  lf_tag {
    key   = aws_lakeformation_lf_tag.confidencialidad.key
    value = "publico"
  }
}

# Las columnas heredan "publico" de la tabla; email y teléfono lo sobrescriben con "pii"
resource "aws_lakeformation_resource_lf_tags" "columnas_pii" {
  table_with_columns {
    database_name = aws_glue_catalog_database.lab.name
    name          = aws_glue_catalog_table.clientes.name
    column_names  = ["email", "telefono"]
  }
  lf_tag {
    key   = aws_lakeformation_lf_tag.confidencialidad.key
    value = "pii"
  }
  depends_on = [aws_lakeformation_resource_lf_tags.tabla]
}

# ---------------------------------------------------------------- Athena
resource "aws_athena_workgroup" "lab" {
  name          = var.prefijo
  force_destroy = true
  configuration {
    enforce_workgroup_configuration = true
    bytes_scanned_cutoff_per_query  = 104857600
    result_configuration {
      output_location = "s3://${aws_s3_bucket.datos.id}/athena-results/"
      encryption_configuration { encryption_option = "SSE_S3" }
    }
  }
}

# ---------------------------------------------------------------- Personas: dos roles que asume gente de la cuenta
locals {
  personas = {
    analista         = "Ve todas las filas, sin columnas PII (por LF-Tags)"
    comercial-madrid = "Ve solo clientes de Madrid y sin saldo (filtro de datos)"
  }
}

resource "aws_iam_role" "persona" {
  for_each    = local.personas
  name        = "${var.prefijo}-${each.key}"
  description = each.value
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${local.cuenta}:root" } # cualquier principal de la cuenta con permiso sts:AssumeRole
      Action    = "sts:AssumeRole"
    }]
  })
}

# IAM solo da acceso a los SERVICIOS. Qué datos ve cada uno lo decide Lake Formation.
resource "aws_iam_role_policy" "persona" {
  for_each = local.personas
  name     = "athena-y-catalogo"
  role     = aws_iam_role.persona[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults", "athena:StopQueryExecution", "athena:GetWorkGroup"]
        Resource = aws_athena_workgroup.lab.arn
      },
      {
        Effect   = "Allow"
        Action   = ["glue:GetDatabase", "glue:GetDatabases", "glue:GetTable", "glue:GetTables", "glue:GetPartitions"]
        Resource = "*"
      },
      { Effect = "Allow", Action = "lakeformation:GetDataAccess", Resource = "*" },
      {
        Sid      = "SoloResultadosDeAthena" # sin acceso S3 a datos/: lo da Lake Formation
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject"]
        Resource = "${aws_s3_bucket.datos.arn}/athena-results/*"
      },
      { Effect = "Allow", Action = ["s3:GetBucketLocation", "s3:ListBucket"], Resource = aws_s3_bucket.datos.arn },
    ]
  })
}

# ---------------------------------------------------------------- Permisos de Lake Formation
# Analista: permisos por expresión de tags. Una tabla nueva etiquetada igual queda cubierta sin tocar nada.
resource "aws_lakeformation_permissions" "analista_bd" {
  principal   = aws_iam_role.persona["analista"].arn
  permissions = ["DESCRIBE"]
  lf_tag_policy {
    resource_type = "DATABASE"
    expression {
      key    = "dominio"
      values = ["clientes"]
    }
  }
  depends_on = [aws_lakeformation_resource_lf_tags.base]
}

resource "aws_lakeformation_permissions" "analista_tablas" {
  principal   = aws_iam_role.persona["analista"].arn
  permissions = ["SELECT", "DESCRIBE"]
  lf_tag_policy {
    resource_type = "TABLE"
    expression {
      key    = "dominio"
      values = ["clientes"]
    }
    expression {
      key    = "confidencialidad"
      values = ["publico"]
    }
  }
  depends_on = [aws_lakeformation_resource_lf_tags.columnas_pii]
}

# Comercial de Madrid: filtro de datos con seguridad por fila y por columna
resource "aws_lakeformation_data_cells_filter" "madrid" {
  table_data {
    database_name    = aws_glue_catalog_database.lab.name
    table_name       = aws_glue_catalog_table.clientes.name
    table_catalog_id = local.cuenta
    name             = "solo_madrid_sin_saldo"
    row_filter {
      filter_expression = "ciudad = 'Madrid'"
    }
    column_wildcard {
      excluded_column_names = ["saldo"]
    }
  }
}

resource "aws_lakeformation_permissions" "comercial_bd" {
  principal   = aws_iam_role.persona["comercial-madrid"].arn
  permissions = ["DESCRIBE"]
  database {
    name = aws_glue_catalog_database.lab.name
  }
}

resource "aws_lakeformation_permissions" "comercial_filtro" {
  principal   = aws_iam_role.persona["comercial-madrid"].arn
  permissions = ["SELECT"]
  data_cells_filter {
    database_name    = aws_glue_catalog_database.lab.name
    table_name       = aws_glue_catalog_table.clientes.name
    table_catalog_id = local.cuenta
    name             = aws_lakeformation_data_cells_filter.madrid.table_data[0].name
  }
}
