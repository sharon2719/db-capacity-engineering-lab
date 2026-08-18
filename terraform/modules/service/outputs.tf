output "instance_id" {
  value = aws_instance.app.id
}

output "instance_public_ip" {
  value = aws_instance.app.public_ip
}

output "load_balancer_dns_name" {
  value = aws_lb.app.dns_name
}
