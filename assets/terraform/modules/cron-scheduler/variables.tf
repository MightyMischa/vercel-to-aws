variable "environment" {
  description = "ACME environment (staging | prod); scopes the schedule group, role and alarm names."
  type        = string
}

variable "cluster_arn" {
  description = "ECS cluster the cron tasks run in."
  type        = string
}

variable "task_definition_arn" {
  description = "Pinned task definition ARN, revision included. Deliberately not the family ARN: RunTask resolves a family to its newest ACTIVE revision, which is how the dbtools family went stale and failed as an empty log stream (docs/operations/aws-staging-db-runbook.md). Terraform owns this family outright, so the pinned revision is always the right one."
  type        = string
}

variable "task_definition_family_arn" {
  description = "Same family without a revision suffix. Used only to build the ecs:RunTask resource wildcard, so a revision bump does not need an IAM change."
  type        = string
}

variable "container_name" {
  description = "Container inside the task definition whose command each schedule overrides."
  type        = string
}

variable "pass_role_arns" {
  description = "Roles the scheduler must be allowed to pass to ECS: the execution role, plus the task role if the family carries one."
  type        = list(string)

  validation {
    condition     = length(var.pass_role_arns) > 0
    error_message = "RunTask cannot start a Fargate task without an execution role to pass."
  }
}

variable "subnet_ids" {
  description = "Subnets the cron tasks run in. They must be PUBLIC while the VPC has no NAT gateway: the task pulls its image from ECR and calls the application over the public URL, and both need egress."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) > 0
    error_message = "At least one subnet is required."
  }
}

variable "security_group_ids" {
  description = "Security groups for the cron tasks. Egress-only is enough; nothing connects to them."
  type        = list(string)
}

variable "assign_public_ip" {
  description = "Without a NAT gateway every RunTask needs a public IP or it never reaches ECR and hangs in PENDING until it is stopped."
  type        = bool
  default     = true
}

variable "log_group_name" {
  description = "CloudWatch log group the cron task definition writes to. The failure metric filter is attached to it."
  type        = string
}

variable "schedules" {
  description = <<-EOT
    The cron surface, keyed by job slug. Each entry becomes one schedule whose
    target overrides the container command to `node scripts/aws/run-cron-job.mjs <key>`.

    `expression` is an EventBridge Scheduler cron expression and is written out
    in full on purpose. Scheduler uses SIX fields
    (minute hour day-of-month month day-of-week year) and numbers days of the
    week with Sunday = 1, so the Unix five-field expressions the application
    documents do NOT transfer literally: Unix `0 3 * * *` is
    `cron(0 3 * * ? *)`, and Unix `0 0 * * 1` (Monday) is `cron(0 0 ? * MON *)`.
    Converting silently in Terraform would put a job on the wrong day with
    nothing to notice it, so the converted form is written here and the Unix
    original is carried in `unix_equivalent` for review.
  EOT
  type = map(object({
    expression      = string
    unix_equivalent = string
    description     = string
  }))

  validation {
    condition     = alltrue([for k, v in var.schedules : can(regex("^[a-z0-9][a-z0-9-]*$", k))])
    error_message = "Schedule keys are job slugs and land in a URL path; they must match ^[a-z0-9][a-z0-9-]*$."
  }

  # Field counting rather than a regex: the point is to catch a five-field Unix
  # expression that was pasted in unconverted, and the API only rejects that at
  # apply time - by which point the rest of the plan has already been applied.
  validation {
    condition = alltrue([
      for k, v in var.schedules :
      startswith(v.expression, "cron(") &&
      endswith(v.expression, ")") &&
      length(split(" ", trimsuffix(trimprefix(v.expression, "cron("), ")"))) == 6
    ])
    error_message = "Every expression must be a six-field EventBridge Scheduler cron(...) expression, e.g. cron(0 3 * * ? *). A five-field Unix expression is not accepted."
  }
}

variable "alarm_topic_arn" {
  description = "SNS topic the two alarms publish to. Empty disables the alarm actions but still creates the alarms, so the state is visible in the console."
  type        = string
  default     = ""
}

variable "tags" {
  description = "Tag-policy tags (Environment, Project, Owner) applied to every resource here."
  type        = map(string)
}
