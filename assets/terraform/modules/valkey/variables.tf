variable "environment" {
  description = "ACME environment (staging | prod); scopes the cache and security-group names."
  type        = string
}

variable "vpc_id" {
  description = "VPC the cache and its security group live in."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnets, at least two in different availability zones."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "ElastiCache Serverless needs at least two subnets in different availability zones."
  }
}

variable "app_security_group_id" {
  description = "The only source allowed to reach 6379 - the security group every ACME task carries."
  type        = string
}

variable "major_engine_version" {
  description = "Valkey major version. 8 is what ElastiCache Serverless offers; the store speaks plain RESP plus EVAL, so nothing here is version-specific."
  type        = string
  default     = "8"
}

variable "max_data_storage_gb" {
  description = "Hard ceiling on stored data. The rate-limit keyspace is a few thousand short-TTL counters; 1 GB is roughly three orders of magnitude of headroom and still a bound."
  type        = number
  default     = 1

  validation {
    condition     = var.max_data_storage_gb >= 1
    error_message = "max_data_storage_gb must be at least 1 (the smallest maximum ElastiCache accepts in GB)."
  }
}

variable "max_ecpu_per_second" {
  description = "Hard ceiling on request throughput. One ECPU is roughly one simple command; 5000/s is far above one task's rate-limit traffic and low enough that a hot loop is a bounded bill."
  type        = number
  default     = 5000

  validation {
    condition     = var.max_ecpu_per_second >= 1000
    error_message = "max_ecpu_per_second must be at least 1000 (the ElastiCache minimum)."
  }
}
