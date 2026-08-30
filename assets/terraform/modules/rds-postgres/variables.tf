variable "environment" {
  description = "ACME environment (staging | prod)."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnet ids (≥ 2 AZs) for the DB subnet group."
  type        = list(string)
}

variable "security_group_ids" {
  description = "Security groups attached to the instance — the db group from the network module."
  type        = list(string)
}

variable "engine_major_version" {
  description = "PostgreSQL major version; drives the parameter-group family. Decided 2026-08-27: 17 (assessment §12, point 8)."
  type        = string
  default     = "17"
}

variable "engine_version" {
  description = "Engine version passed to RDS. A bare major lets RDS pick the current minor; auto_minor_version_upgrade keeps it moving."
  type        = string
  default     = "17"
}

variable "instance_class" {
  description = "db.t4g.micro for staging (assessment §9.2), db.t4g.small for prod (§7.2)."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_name" {
  type    = string
  default = "acme"
}

variable "allocated_storage" {
  description = "GiB of gp3. The production database is 11.6 MB; 20 is the RDS minimum."
  type        = number
  default     = 20
}

variable "max_allocated_storage" {
  description = "Storage autoscaling ceiling in GiB (0 disables)."
  type        = number
  default     = 50
}

variable "multi_az" {
  description = "Single-AZ to start; Multi-AZ at go-live (assessment §7.2)."
  type        = bool
  default     = false
}

variable "backup_retention_period" {
  description = "Days of automated backups (PITR window). 7 for staging, 35 for prod."
  type        = number
  default     = 7
}

variable "org_daily_backup" {
  description = "Tag the instance Backup=daily so the organisation backup policy (35-day vault copies) covers it. Off for staging — PITR is enough and the vault copies cost storage."
  type        = bool
  default     = false
}

variable "deletion_protection" {
  description = "false for staging so the §9.3 destroy lever works; true for prod."
  type        = bool
  default     = false
}

variable "skip_final_snapshot" {
  description = "true for staging (seed data, nothing to keep); false for prod."
  type        = bool
  default     = true
}

variable "apply_immediately" {
  description = "Apply modifications outside the maintenance window. Fine for staging."
  type        = bool
  default     = true
}
