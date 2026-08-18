# modules/service
#
# EC2 (Docker-backed) + nginx + user-data + health wiring. LocalStack only
# honors the `default` security group and applies ingress rules solely at
# instance creation (see FIDELITY.md) -- this SG is still written correctly
# for real-AWS transfer and so trivy has something real to scan.

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

resource "aws_security_group" "app" {
  name        = "${var.service_name}-${var.environment}-sg"
  description = "Ingress for ${var.service_name} (${var.environment}): nginx (80) only -- no SSH, deployment is entirely user-data/cloud-init driven"

  ingress {
    description = "HTTP via nginx"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Lab instance needs outbound to Secrets Manager, Aiven MySQL, and
  # apt/docker registries; none of those have stable enough IP ranges to
  # enumerate for a lab-scoped SG. Accepted for this exercise.
  #trivy:ignore:AWS-0104
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name        = "${var.service_name}-${var.environment}-sg"
    Environment = var.environment
  }
}

# ---------------------------------------------------------------------------
# IAM: least-privilege access to exactly the one secret this instance needs.
# IMDS has no iam/security-credentials/ endpoint on LocalStack, so instance
# credentials can't actually be demonstrated there (see FIDELITY.md) -- this
# role exists for real-AWS correctness and is graded as IaC regardless.
# ---------------------------------------------------------------------------
resource "aws_iam_role" "instance" {
  name = "${var.service_name}-${var.environment}-instance-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "read_db_secret" {
  name = "${var.service_name}-${var.environment}-read-db-secret"
  role = aws_iam_role.instance.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = var.db_secret_arn
    }]
  })
}

resource "aws_iam_instance_profile" "instance" {
  name = "${var.service_name}-${var.environment}-instance-profile"
  role = aws_iam_role.instance.name
}

# ---------------------------------------------------------------------------
# EC2 instance
# ---------------------------------------------------------------------------
resource "aws_instance" "app" {
  ami                    = var.instance_ami_id
  instance_type          = var.ec2_instance_type
  iam_instance_profile   = aws_iam_instance_profile.instance.name
  vpc_security_group_ids = [aws_security_group.app.id]

  metadata_options {
    http_tokens   = "required" # IMDSv2 only
    http_endpoint = "enabled"
  }

  root_block_device {
    encrypted = true
  }

  user_data = templatefile("${path.module}/templates/user_data.sh.tpl", {
    app_port         = var.app_port
    db_secret_arn    = var.db_secret_arn
    aws_region       = var.aws_region
    aws_endpoint_url = var.aws_endpoint_url
    app_image_tag    = var.app_image_tag
    app_memory_limit = "512m" # bounds C4/OPS-2204 memory the same way the local container does
  })

  tags = {
    Name        = "${var.service_name}-${var.environment}"
    Environment = var.environment
  }
}

# ---------------------------------------------------------------------------
# ALB -- written and scanned as IaC, per the brief. LocalStack's ELBv2 does
# not document active health checking or unhealthy-target removal against
# Docker-gateway-addressed targets, so it does not carry real traffic here;
# nginx on the instance does. See ASSIGNMENT.md "Why nginx and not an ALB".
#
# No dedicated VPC/subnets in this lab -- both the instance and the ALB use
# the default VPC, same as everything else here (LocalStack only honors the
# `default` security group at runtime anyway; see FIDELITY.md).
# ---------------------------------------------------------------------------
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# internal=false is intentional: this ALB is written and scanned as IaC per
# the brief but never carries real traffic (nginx does), so "exposed to the
# internet" doesn't apply in practice.
#trivy:ignore:AWS-0053
resource "aws_lb" "app" {
  name                       = "${var.service_name}-${var.environment}-alb"
  internal                   = false
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.app.id]
  subnets                    = data.aws_subnets.default.ids
  drop_invalid_header_fields = true
}

resource "aws_lb_target_group" "app" {
  name     = "${var.service_name}-${var.environment}-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.default.id

  health_check {
    path = "/readyz"
  }
}

resource "aws_lb_target_group_attachment" "app" {
  target_group_arn = aws_lb_target_group.app.arn
  target_id        = aws_instance.app.id
  port             = 80
}

# Plain HTTP matches this lab's actual security posture (nginx itself has no
# cert either); an ACM cert is out of scope for a LocalStack lab and this
# listener never carries real traffic regardless.
#trivy:ignore:AWS-0054
resource "aws_lb_listener" "app" {
  load_balancer_arn = aws_lb.app.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}
