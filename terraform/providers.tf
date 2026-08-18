terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  backend "s3" {
    # Bucket/key/region/dynamodb_table are supplied at `terraform init` time
    # via -backend-config, written by the group's bootstrap script. Nothing
    # LocalStack-specific belongs here -- see NOTE in README.
  }
}

# No `endpoints {}` block on purpose: this is the same provider block real
# AWS would use. `make up` runs `tflocal apply`, not `terraform apply` --
# tflocal (github.com/localstack/terraform-local) transparently injects the
# LocalStack service endpoints at apply time. Point this root at real AWS by
# running plain `terraform` with real credentials; nothing here changes.
provider "aws" {
  region = var.aws_region

  # Credentials come from the standard SDK env vars (AWS_ACCESS_KEY_ID /
  # AWS_SECRET_ACCESS_KEY), not hardcoded here. `make up` exports the
  # LocalStack convention (both "test") before calling tflocal; a real AWS
  # run exports real credentials instead. Same provider block either way.
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}
