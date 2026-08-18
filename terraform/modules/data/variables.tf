variable "service_name" {
  type = string
}

variable "environment" {
  type = string
}

variable "db_engine" {
  type    = string
  default = "mysql"
}

variable "db_host" {
  type      = string
  sensitive = true
}

variable "db_port" {
  type = number
}

variable "db_username" {
  type = string
}

variable "db_password" {
  type      = string
  sensitive = true
}

variable "db_name" {
  type = string
}
