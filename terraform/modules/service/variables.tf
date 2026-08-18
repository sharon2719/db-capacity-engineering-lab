variable "service_name" {
  type = string
}

variable "environment" {
  type = string
}

variable "ec2_instance_type" {
  type    = string
  default = "t3.small"
}

variable "instance_ami_id" {
  description = "Boot AMI for the Docker-backed instance (Ubuntu 22.04 on LocalStack)."
  type        = string
}

variable "app_image_tag" {
  description = "localstack-ec2/<service_name>:ami-<sha12> -- docker run by user-data via the shared Docker socket."
  type        = string
}

variable "app_port" {
  type    = number
  default = 3000
}

variable "aws_region" {
  type = string
}

variable "aws_endpoint_url" {
  description = "Empty on real AWS; set only for LocalStack runs. See root variables.tf."
  type        = string
  default     = ""
}

variable "db_secret_arn" {
  description = "ARN only -- user-data receives this and the app calls GetSecretValue. Never the secret value."
  type        = string
}
