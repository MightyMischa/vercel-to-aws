# RDS for PostgreSQL for one ACME environment — Single-AZ, gp3, PITR on,
# private subnets, reachable only through the security groups passed in.
#
# The master user is literally named `postgres`: the migrations run
# `SET LOCAL ROLE postgres` eight times (hand-applied history on Supabase,
# where the migrator is a real superuser). On RDS the master user is only
# rds_superuser, so keeping the name makes those statements a no-op instead
# of a "role does not exist". Whether `CREATE ROLE … BYPASSRLS` passes without
# a real superuser is exactly what the first RunTask (assessment §11.2, phase
# 3) is there to find out.
#
# The master password is generated and rotated by RDS itself
# (manage_master_user_password): it never enters Terraform state, and the
# migrate task reads username/password as separate secret keys and assembles
# the URL at start (docker/migrate-entrypoint.sh) — a composed connection-string
# secret would go stale on the first rotation.

resource "aws_db_subnet_group" "this" {
  name        = "acme-${var.environment}"
  description = "ACME ${var.environment} - private subnets"
  subnet_ids  = var.subnet_ids

  tags = { Name = "acme-${var.environment}" }
}

resource "aws_db_parameter_group" "this" {
  name        = "acme-${var.environment}-postgres${var.engine_major_version}"
  family      = "postgres${var.engine_major_version}"
  description = "ACME ${var.environment} - PostgreSQL ${var.engine_major_version}"

  # Explicit even though it is the engine default: every client — Prisma in the
  # tasks, an operator with psql — must speak TLS (sslmode=require in the URL).
  parameter {
    name  = "rds.force_ssl"
    value = "1"
    # Static parameter: RDS only picks it up on reboot, and it reports it back
    # as pending-reboot. Saying so explicitly is what stops every later plan
    # from proposing the same no-op change.
    apply_method = "pending-reboot"
  }

  # Slow-query visibility without a full statement log. 2 s is far above the
  # app's own statement_timeout (10 s cap per query) and catches only outliers.
  parameter {
    name  = "log_min_duration_statement"
    value = "2000"
  }

  tags = { Name = "acme-${var.environment}-postgres${var.engine_major_version}" }
}

resource "aws_db_instance" "this" {
  identifier = "acme-${var.environment}"

  engine         = "postgres"
  engine_version = var.engine_version
  instance_class = var.instance_class

  db_name  = var.db_name
  username = "postgres"

  manage_master_user_password = true

  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true

  multi_az            = var.multi_az
  publicly_accessible = false
  network_type        = "IPV4"

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = var.security_group_ids
  parameter_group_name   = aws_db_parameter_group.this.name
  ca_cert_identifier     = "rds-ca-rsa2048-g1"

  # PITR: automated backups with a retention window. The org backup policy
  # (tag Backup=daily, 35 days) is opt-in per instance and left OFF for
  # staging — see variables.tf.
  backup_retention_period = var.backup_retention_period
  backup_window           = "02:00-03:00" # UTC — 04:00–05:00 CEST, before the 05:00 daily cron
  maintenance_window      = "Sun:03:00-Sun:04:00"
  copy_tags_to_snapshot   = true

  auto_minor_version_upgrade = true
  apply_immediately          = var.apply_immediately

  # Off by default: Performance Insights is free for 7 days of retention but
  # not on t4g.micro; enable when a real workload needs it.
  performance_insights_enabled = false
  monitoring_interval          = 0

  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = var.skip_final_snapshot
  final_snapshot_identifier = var.skip_final_snapshot ? null : "acme-${var.environment}-final"

  tags = merge(
    { Name = "acme-${var.environment}" },
    var.org_daily_backup ? { Backup = "daily" } : {},
  )
}
