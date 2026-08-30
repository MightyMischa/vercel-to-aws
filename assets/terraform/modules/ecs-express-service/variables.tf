variable "environment" {
  description = "ACME environment (staging | prod); scopes names and the secret path acme/<environment>/*."
  type        = string
}

variable "cluster_name" {
  description = "ECS cluster the service runs in."
  type        = string
}

variable "image" {
  description = "Runtime image, fully qualified (…/acme:staging-<sha>)."
  type        = string
}

variable "execution_role_arn" {
  description = "Pulls the image, writes logs, reads the acme/<environment>/* secrets."
  type        = string
}

variable "infrastructure_role_arn" {
  description = "Lets ECS create and manage the load balancer, target groups, security groups and scaling. Immutable once the service exists."
  type        = string
}

variable "task_role_arn" {
  description = "Identity of the application PROCESS - what the AWS SDK inside the container picks up from the credential chain. Distinct from execution_role_arn, which is the ECS agent's. Empty means no task role, i.e. the container gets no AWS credentials at all."
  type        = string
  default     = ""
}

variable "subnet_ids" {
  description = "Public subnets: without a NAT gateway a task needs a public address to reach ECR."
  type        = list(string)
}

variable "security_group_ids" {
  description = "The app security group — the only source the database accepts."
  type        = list(string)
}

variable "app_url" {
  description = "Canonical origin of this environment, e.g. https://staging.app.example.com. Must match what the image was built with."
  type        = string
}

variable "db_host" {
  type = string
}

variable "db_port" {
  type    = number
  default = 5432
}

variable "db_name" {
  type    = string
  default = "acme"
}

variable "cpu" {
  description = "CPU units. 512 = 0.5 vCPU (assessment §9.2)."
  type        = number
  default     = 512
}

variable "memory" {
  description = "MiB. The Next.js server sits well under 1024 with one task."
  type        = number
  default     = 1024
}

variable "task_count" {
  description = "Both the minimum and the maximum. Stays at 1 until the AWS adapters land (§11.2 phase 5): with two tasks the in-memory rate limiter and the ISR cache would silently disagree."
  type        = number
  default     = 1

  validation {
    condition     = var.task_count >= 1
    error_message = "task_count must be at least 1."
  }
}

variable "health_check_path" {
  description = "Readiness (probes the database), not liveness."
  type        = string
  default     = "/api/health"
}

# "optional" describes the CALLER's choice, not a property ECS has. There is no
# optional secret at the ECS level: every entry in a container's `secrets` list
# is resolved by the agent BEFORE the container starts, and one that does not
# exist under acme/<environment>/* fails the task start outright
# (ResourceInitializationError) rather than leaving the variable unset. The list
# is therefore an opt-in register — add a name in the same change that uploads
# the secret, never ahead of it.
variable "optional_secret_names" {
  description = "Secrets to inject once each exists under acme/<environment>/* (ANTHROPIC_API_KEY, RESEND_API_KEY, STRIPE_SECRET_KEY, INNGEST_SIGNING_KEY, …). NOT optional in any ECS sense: the agent resolves every entry before the container starts, so a name with no secret behind it makes the task fail to start. Add each one only after it is uploaded."
  type        = list(string)
  default     = []
}

variable "extra_environment" {
  description = "Additional plain environment variables, merged over the defaults."
  type        = map(string)
  default     = {}
}

variable "log_retention_days" {
  type    = number
  default = 30
}
