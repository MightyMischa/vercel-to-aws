variable "environment" {
  description = "ACME environment (staging | prod); scopes every resource name."
  type        = string
}

variable "vpc_cidr" {
  description = "VPC CIDR. /16 so the /24 subnets are carved with cidrsubnet(…, 8, n)."
  type        = string
  default     = "10.40.0.0/16"
}

variable "az_count" {
  description = "Number of availability zones (ECS Express Mode and RDS subnet groups need at least 2)."
  type        = number
  default     = 2

  validation {
    condition     = var.az_count >= 2 && var.az_count <= 3
    error_message = "az_count must be 2 or 3."
  }
}
