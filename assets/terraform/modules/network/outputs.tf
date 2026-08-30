output "vpc_id" {
  value = aws_vpc.this.id
}

output "public_subnet_ids" {
  description = "Tasks and the Express-managed ALB live here (public IPv4, no NAT)."
  value       = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  description = "Data services only; no route to the internet."
  value       = aws_subnet.private[*].id
}

output "app_security_group_id" {
  description = "Attach to every ACME task; it is the only source the database accepts."
  value       = aws_security_group.app.id
}

output "db_security_group_id" {
  value = aws_security_group.db.id
}

output "availability_zones" {
  value = local.azs
}
