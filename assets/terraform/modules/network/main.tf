# Network for one ACME environment: a VPC over two AZs with public subnets
# (ECS tasks, the Express-managed ALB) and private subnets (RDS, later Valkey).
#
# No NAT gateway — deliberately (assessment §5). The tasks need egress to
# Anthropic, Stripe, Resend, Inngest and Sentry, so they run in the PUBLIC
# subnets with a public IPv4 each (≈ 3.6 $/month per address); a NAT gateway
# would cost ~35 $/month before the first byte. The database has no reason to
# reach the internet and sits in the private subnets, reachable only from the
# app security group.

data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = slice(sort(data.aws_availability_zones.available.names), 0, var.az_count)
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "acme-${var.environment}" }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "acme-${var.environment}" }
}

# 10.x.0.0/24, 10.x.1.0/24 … public; 10.x.10.0/24, 10.x.11.0/24 … private.
resource "aws_subnet" "public" {
  count = var.az_count

  vpc_id                  = aws_vpc.this.id
  availability_zone       = local.azs[count.index]
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, count.index)
  map_public_ip_on_launch = true

  tags = { Name = "acme-${var.environment}-public-${local.azs[count.index]}", Tier = "public" }
}

resource "aws_subnet" "private" {
  count = var.az_count

  vpc_id            = aws_vpc.this.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 10 + count.index)

  tags = { Name = "acme-${var.environment}-private-${local.azs[count.index]}", Tier = "private" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "acme-${var.environment}-public" }
}

resource "aws_route" "public_internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  count = var.az_count

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# Private: local routes only. Nothing in here ever talks to the internet.
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "acme-${var.environment}-private" }
}

resource "aws_route_table_association" "private" {
  count = var.az_count

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

# --- Security groups ---------------------------------------------------------
# `app` is the identity of every ACME task (web service, migrate RunTask).
# It carries no ingress rule of its own: the Express-managed ALB security
# group handles ALB → task, and the RunTask needs none. Its job is to be the
# ONLY source the database accepts.
resource "aws_security_group" "app" {
  name        = "acme-app-${var.environment}"
  description = "ACME tasks (web + migrate). Egress to the internet, no ingress of its own."
  vpc_id      = aws_vpc.this.id

  tags = { Name = "acme-app-${var.environment}" }
}

resource "aws_vpc_security_group_egress_rule" "app_ipv4" {
  security_group_id = aws_security_group.app.id
  description       = "All egress (Anthropic, Stripe, Resend, Inngest, Sentry, ECR, RDS)"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_security_group" "db" {
  name        = "acme-db-${var.environment}"
  description = "ACME PostgreSQL. Accepts 5432 from the app security group only."
  vpc_id      = aws_vpc.this.id

  tags = { Name = "acme-db-${var.environment}" }
}

resource "aws_vpc_security_group_ingress_rule" "db_from_app" {
  security_group_id            = aws_security_group.db.id
  description                  = "PostgreSQL from ACME tasks"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.app.id
}
