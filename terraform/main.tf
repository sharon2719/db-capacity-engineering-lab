module "data" {
  source = "./modules/data"

  service_name = var.service_name
  environment  = var.environment

  db_engine   = "mysql"
  db_host     = var.db_host
  db_port     = var.db_port
  db_username = var.db_username
  db_password = var.db_password
  db_name     = var.db_name
}

module "service" {
  source = "./modules/service"

  service_name      = var.service_name
  environment       = var.environment
  ec2_instance_type = var.ec2_instance_type
  instance_ami_id   = var.instance_ami_id
  app_image_tag     = var.app_image_tag
  app_port          = var.app_port
  aws_region        = var.aws_region
  aws_endpoint_url  = var.aws_endpoint_url

  db_secret_arn = module.data.secret_arn
}
