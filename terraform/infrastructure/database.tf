# Purpose: Builds the two-region Aurora Global Database and access controls.
# Modules: None; this file consumes database subnet outputs from the VPC modules.

resource "aws_security_group" "primary_database" {
  provider    = aws.primary
  name_prefix = "${var.project_name}-primary-db-"
  description = "Aurora PostgreSQL access from both application VPCs"
  vpc_id      = module.primary_vpc.vpc_id

  ingress {
    description = "PostgreSQL from application VPCs"
    protocol    = "tcp"
    from_port   = 5432
    to_port     = 5432
    cidr_blocks = [var.primary_vpc_cidr, var.secondary_vpc_cidr]
  }

  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }

  lifecycle { create_before_destroy = true }
}

resource "aws_security_group" "secondary_database" {
  provider    = aws.secondary
  name_prefix = "${var.project_name}-secondary-db-"
  description = "Aurora PostgreSQL access from both application VPCs"
  vpc_id      = module.secondary_vpc.vpc_id

  ingress {
    description = "PostgreSQL from application VPCs"
    protocol    = "tcp"
    from_port   = 5432
    to_port     = 5432
    cidr_blocks = [var.primary_vpc_cidr, var.secondary_vpc_cidr]
  }

  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }

  lifecycle { create_before_destroy = true }
}

# The primary and secondary regional clusters join this shared replication
# topology as writer and read-only members, respectively.
resource "aws_rds_global_cluster" "this" {
  provider                  = aws.primary
  global_cluster_identifier = var.project_name
  engine                    = "aurora-postgresql"
  engine_version            = "16.8"
  database_name             = var.db_name
  deletion_protection       = false
  force_destroy             = true
}

ephemeral "random_password" "database" {
  length           = 32
  special          = true
  override_special = "!#$%&*()-_=+[]{}:?"
}

resource "aws_secretsmanager_secret" "database" {
  provider                = aws.primary
  name                    = "${var.project_name}/aurora-master"
  recovery_window_in_days = 0

  replica {
    region = var.secondary_region
  }
}

resource "aws_rds_cluster" "primary" {
  provider = aws.primary

  cluster_identifier         = "${var.project_name}-primary"
  global_cluster_identifier  = aws_rds_global_cluster.this.id
  engine                     = aws_rds_global_cluster.this.engine
  engine_version             = aws_rds_global_cluster.this.engine_version
  database_name              = var.db_name
  master_username            = var.db_username
  master_password_wo         = local.database_password
  master_password_wo_version = 1
  db_subnet_group_name       = module.primary_vpc.database_subnet_group_name
  vpc_security_group_ids     = [aws_security_group.primary_database.id]
  storage_encrypted          = true
  backup_retention_period    = 1
  skip_final_snapshot        = true
}

resource "aws_secretsmanager_secret_version" "database" {
  provider  = aws.primary
  secret_id = aws_secretsmanager_secret.database.id

  # The global endpoint follows the writer after a managed switchover or failover.
  secret_string_wo = jsonencode({
    engine   = "postgres"
    host     = aws_rds_global_cluster.this.endpoint
    port     = 5432
    dbname   = var.db_name
    username = var.db_username
    password = ephemeral.random_password.database.result
  })
  secret_string_wo_version = 1
}

# Read the stored password back instead of using random_password directly: it
# generates a new value on every run, so an apply repeated after a partial
# failure would otherwise set a password that differs from the stored one.
ephemeral "aws_secretsmanager_secret_version" "database" {
  provider  = aws.primary
  secret_id = aws_secretsmanager_secret_version.database.secret_id
}

locals {
  database_password = jsondecode(ephemeral.aws_secretsmanager_secret_version.database.secret_string)["password"]
}

resource "aws_rds_cluster_instance" "primary" {
  provider = aws.primary

  identifier         = "${var.project_name}-primary-1"
  cluster_identifier = aws_rds_cluster.primary.id
  instance_class     = "db.r6g.large"
  engine             = aws_rds_cluster.primary.engine
  engine_version     = aws_rds_cluster.primary.engine_version
}

data "aws_kms_key" "secondary_rds" {
  provider = aws.secondary
  key_id   = "alias/aws/rds"
}

resource "aws_rds_cluster" "secondary" {
  provider = aws.secondary

  cluster_identifier        = "${var.project_name}-secondary"
  global_cluster_identifier = aws_rds_global_cluster.this.id
  engine                    = aws_rds_global_cluster.this.engine
  engine_version            = aws_rds_global_cluster.this.engine_version
  db_subnet_group_name      = module.secondary_vpc.database_subnet_group_name
  vpc_security_group_ids    = [aws_security_group.secondary_database.id]
  storage_encrypted         = true
  kms_key_id                = data.aws_kms_key.secondary_rds.arn
  skip_final_snapshot       = true

  # Aurora requires a provisioned primary instance before adding a secondary member.
  depends_on = [aws_rds_cluster_instance.primary]
}

resource "aws_rds_cluster_instance" "secondary" {
  provider = aws.secondary

  identifier         = "${var.project_name}-secondary-1"
  cluster_identifier = aws_rds_cluster.secondary.id
  instance_class     = "db.r6g.large"
  engine             = aws_rds_cluster.secondary.engine
  engine_version     = aws_rds_cluster.secondary.engine_version
}
