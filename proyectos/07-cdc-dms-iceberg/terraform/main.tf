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

# ---------------------------------------------------------------- Red: la BD solo acepta a DMS y a tu IP
resource "aws_security_group" "dms" {
  name        = "${var.prefijo}-dms"
  description = "Instancia de replicacion DMS"
  vpc_id      = data.aws_vpc.defecto.id
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"] # DMS necesita salir a S3 y Secrets Manager
  }
}

resource "aws_security_group" "rds" {
  name        = "${var.prefijo}-rds"
  description = "PostgreSQL de origen"
  vpc_id      = data.aws_vpc.defecto.id
  ingress {
    description     = "DMS"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.dms.id]
  }
  ingress {
    description = "Tu IP, para ejecutar sql/01_origen.sql"
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    cidr_blocks = [var.mi_ip_cidr]
  }
}

# ---------------------------------------------------------------- RDS PostgreSQL con replicación lógica
resource "aws_db_subnet_group" "origen" {
  name       = "${var.prefijo}-origen"
  subnet_ids = data.aws_subnets.defecto.ids
}

resource "aws_db_parameter_group" "cdc" {
  name   = "${var.prefijo}-pg17-cdc"
  family = "postgres17"
  parameter {
    name         = "rds.logical_replication" # activa wal_level = logical: sin esto no hay CDC
    value        = "1"
    apply_method = "pending-reboot"
  }
  parameter {
    name  = "wal_sender_timeout"
    value = "0" # 0 = no cortar conexiones inactivas (válido para DMS; si no es 0, DMS exige >= 10000 ms)
  }
}

resource "random_password" "bd" {
  length  = 24
  special = false
}

resource "aws_db_instance" "origen" {
  identifier                 = "${var.prefijo}-origen"
  engine                     = "postgres"
  engine_version             = "17"
  instance_class             = "db.t4g.micro" # la más barata; capa gratuita en cuentas nuevas
  allocated_storage          = 20
  storage_type               = "gp3"
  storage_encrypted          = true
  db_name                    = "tienda"
  username                   = "dms_admin"
  password                   = random_password.bd.result
  parameter_group_name       = aws_db_parameter_group.cdc.name
  db_subnet_group_name       = aws_db_subnet_group.origen.name
  vpc_security_group_ids     = [aws_security_group.rds.id]
  publicly_accessible        = true # solo para el laboratorio; el SG limita el acceso a tu IP
  backup_retention_period    = 1    # en RDS, los backups automáticos activan la retención del WAL
  skip_final_snapshot        = true
  apply_immediately          = true
  auto_minor_version_upgrade = true
}

# Secreto con el formato que espera DMS (host, port, username, password)
resource "aws_secretsmanager_secret" "bd" {
  name                    = "${var.prefijo}/postgres-origen"
  recovery_window_in_days = 0 # laboratorio: borrado inmediato al destruir
}

resource "aws_secretsmanager_secret_version" "bd" {
  secret_id = aws_secretsmanager_secret.bd.id
  secret_string = jsonencode({
    username = aws_db_instance.origen.username
    password = random_password.bd.result
    host     = aws_db_instance.origen.address
    port     = aws_db_instance.origen.port
    dbname   = aws_db_instance.origen.db_name
  })
}

# ---------------------------------------------------------------- S3 destino (zona raw del CDC)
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

# ---------------------------------------------------------------- IAM para DMS
data "aws_iam_policy_document" "confianza_dms" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["dms.amazonaws.com"]
    }
  }
}

# Rol de cuenta con nombre fijo que DMS usa para crear interfaces de red en la VPC
resource "aws_iam_role" "dms_vpc" {
  count              = var.crear_rol_dms_vpc ? 1 : 0
  name               = "dms-vpc-role"
  assume_role_policy = data.aws_iam_policy_document.confianza_dms.json
}

resource "aws_iam_role_policy_attachment" "dms_vpc" {
  count      = var.crear_rol_dms_vpc ? 1 : 0
  role       = aws_iam_role.dms_vpc[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonDMSVPCManagementRole"
}

resource "aws_iam_role" "dms" {
  name               = "${var.prefijo}-dms-role"
  assume_role_policy = data.aws_iam_policy_document.confianza_dms.json
}

resource "aws_iam_role_policy" "dms" {
  name = "secreto-y-s3"
  role = aws_iam_role.dms.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "LeerSecreto", Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = aws_secretsmanager_secret.bd.arn },
      { Sid = "EscribirCdc", Effect = "Allow", Action = ["s3:PutObject", "s3:DeleteObject", "s3:PutObjectTagging"], Resource = "${aws_s3_bucket.datos.arn}/raw/*" },
      { Sid = "ListarBucket", Effect = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.datos.arn },
    ]
  })
}

# ---------------------------------------------------------------- DMS Serverless: origen → destino
resource "aws_dms_replication_subnet_group" "dms" {
  replication_subnet_group_id          = "${var.prefijo}-dms"
  replication_subnet_group_description = "Subredes de la VPC por defecto"
  subnet_ids                           = data.aws_subnets.defecto.ids
  depends_on                           = [aws_iam_role_policy_attachment.dms_vpc]
}

resource "aws_dms_endpoint" "origen" {
  endpoint_id                     = "${var.prefijo}-origen-postgres"
  endpoint_type                   = "source"
  engine_name                     = "postgres"
  database_name                   = aws_db_instance.origen.db_name
  secrets_manager_arn             = aws_secretsmanager_secret.bd.arn
  secrets_manager_access_role_arn = aws_iam_role.dms.arn
  ssl_mode                        = "require"

  postgres_settings {
    heartbeat_enable    = true # evita que el slot de replicación retenga WAL sin límite cuando no hay cambios
    heartbeat_frequency = 5
  }
  depends_on = [aws_secretsmanager_secret_version.bd, aws_iam_role_policy.dms]
}

resource "aws_dms_s3_endpoint" "destino" {
  endpoint_id              = "${var.prefijo}-destino-s3"
  endpoint_type            = "target"
  bucket_name              = aws_s3_bucket.datos.id
  bucket_folder            = "raw"
  service_access_role_arn  = aws_iam_role.dms.arn
  data_format              = "parquet"
  parquet_version          = "parquet-2-0"
  include_op_for_full_load = true        # columna Op también en la carga inicial (I)
  timestamp_column_name    = "ts_cambio" # momento del commit en el origen: sirve para ordenar cambios
  cdc_max_batch_interval   = 60          # un fichero por minuto como mucho
  encryption_mode          = "SSE_S3"
  depends_on               = [aws_iam_role_policy.dms]
}

resource "aws_dms_replication_config" "cdc" {
  replication_config_identifier = "${var.prefijo}-cdc"
  replication_type              = "full-load-and-cdc"
  source_endpoint_arn           = aws_dms_endpoint.origen.endpoint_arn
  target_endpoint_arn           = aws_dms_s3_endpoint.destino.endpoint_arn
  start_replication             = var.iniciar_replicacion # primero crea las tablas en el origen (sql/01_origen.sql)

  table_mappings = jsonencode({
    rules = [{
      rule-type      = "selection"
      rule-id        = "1"
      rule-name      = "esquema-public"
      object-locator = { schema-name = "public", table-name = "%" }
      rule-action    = "include"
    }]
  })

  compute_config {
    replication_subnet_group_id = aws_dms_replication_subnet_group.dms.replication_subnet_group_id
    vpc_security_group_ids      = [aws_security_group.dms.id]
    min_capacity_units          = 1
    max_capacity_units          = 2 # DCU: tope de coste
    multi_az                    = false
  }
}

# ---------------------------------------------------------------- Catálogo y Athena
resource "aws_glue_catalog_database" "lab" {
  name = replace("${var.prefijo}_db", "-", "_")
}

resource "aws_athena_workgroup" "lab" {
  name          = var.prefijo
  force_destroy = true
  configuration {
    enforce_workgroup_configuration    = true
    bytes_scanned_cutoff_per_query     = 104857600 # 100 MB por consulta como mucho
    publish_cloudwatch_metrics_enabled = true
    result_configuration {
      output_location = "s3://${aws_s3_bucket.datos.id}/athena-results/"
      encryption_configuration { encryption_option = "SSE_S3" }
    }
  }
}
