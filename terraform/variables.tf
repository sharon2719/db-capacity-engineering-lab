variable "aws_region" {
  description = "AWS region. Arbitrary on LocalStack; a real region on real AWS."
  type        = string
  default     = "us-east-1"
}

variable "environment" {
  type    = string
  default = "dev"
}

variable "service_name" {
  description = "Name of the individual service being rehosted."
  type        = string
  default     = "capacity-api"
}

# --- Aiven MySQL (real managed MySQL, provisioned out-of-band at aiven.io) --
# RDS is not on the LocalStack free Hobby tier, so the `data` module does not
# provision a database -- it only writes these connection details into
# Secrets Manager. See terraform/modules/data/main.tf and FIDELITY.md.
variable "db_host" {
  type      = string
  sensitive = true
}

variable "db_port" {
  type    = number
  default = 12691 # Aiven assigns this per-service; override in tfvars/CI
}

variable "db_username" {
  type    = string
  default = "avnadmin"
}

variable "db_password" {
  type      = string
  sensitive = true
}

variable "db_name" {
  type    = string
  default = "capacity_lab"
}

# --- EC2 / app image ---------------------------------------------------------
variable "ec2_instance_type" {
  type    = string
  default = "t3.small" # 2 vCPU / 2 GiB: headroom for nginx + app; t3.micro is too tight
}

# LocalStack's pre-downloaded Ubuntu 22.04 Docker-backed AMI. This is the
# instance's *boot* AMI -- the app itself is a separate image run as a
# sibling container from user-data (see modules/service). Confirmed against
# LocalStack's EC2 docs (docs.localstack.cloud/aws/services/ec2); re-verify
# this ID if LocalStack changes it.
variable "instance_ami_id" {
  type    = string
  default = "ami-df5de72bdb3b"
}

# Tag the CI pipeline applies to the freshly built + scanned app image:
# localstack-ec2/<service_name>:ami-<sha12>. user-data `docker run`s this
# exact tag via the Docker socket LocalStack mounts inside every instance --
# no registry involved.
variable "app_image_tag" {
  type = string
}

variable "app_port" {
  type    = number
  default = 3000
}

# Set only for LocalStack runs; left empty (unset) for real AWS so the app's
# AWS SDK falls through to instance-profile credentials via IMDS instead of
# the LocalStack "test"/"test" env pair. This is infra-level wiring, not an
# `if (isLocalStack)` branch in application code.
variable "aws_endpoint_url" {
  type    = string
  default = "http://localhost.localstack.cloud:4566"
}
