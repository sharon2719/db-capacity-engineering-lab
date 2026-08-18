# modules/data
#
# RDS is not available on the LocalStack free Hobby tier, so this module does
# not provision a database -- the database is a real managed Aiven MySQL
# instance created out-of-band (aiven.io free plan). This module takes those
# connection details as input and writes them into Secrets Manager with the
# standard envelope, so the app never sees a hardcoded credential either way.
# On real AWS this module's shape is identical whether the backing store is
# Aiven or RDS -- Secrets Manager doesn't care who issued the credential.

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

resource "aws_secretsmanager_secret" "db" {
  name        = "${var.service_name}/${var.environment}/db-credentials"
  description = "DB credentials for ${var.service_name} (${var.environment})"
}

resource "aws_secretsmanager_secret_version" "db" {
  secret_id = aws_secretsmanager_secret.db.id

  secret_string = jsonencode({
    engine   = var.db_engine
    username = var.db_username
    password = var.db_password
    host     = var.db_host
    port     = var.db_port
    dbname   = var.db_name
  })
}
