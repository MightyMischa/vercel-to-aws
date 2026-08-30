variable "environment" {
  description = "ACME environment this role serves (staging | prod)."
  type        = string
}

variable "github_repository" {
  description = "owner/name of the GitHub repository allowed to assume the role."
  type        = string
}

variable "github_environment" {
  description = "GitHub Environment whose jobs may assume the role (exact match)."
  type        = string
}

variable "oidc_provider_arn" {
  description = "The account's GitHub OIDC provider (module github-oidc output)."
  type        = string
}

variable "cluster_name" {
  description = "ECS cluster the task may be started in (name, not ARN)."
  type        = string
}

variable "task_families" {
  description = "Task-definition families the role may register and run (migrate, and the database gates)."
  type        = list(string)
}

variable "execution_role_arn" {
  description = "ECS task execution role named by the task definition (PassRole target)."
  type        = string
}

variable "log_group_name" {
  description = "CloudWatch log group of the task, readable by the role."
  type        = string
}

variable "ecr_repository_arns" {
  description = "ECR repositories the role may DescribeImages on."
  type        = list(string)
}
