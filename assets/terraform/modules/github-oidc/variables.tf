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

variable "repository_arns" {
  description = "ECR repository ARNs the role may push to."
  type        = list(string)
}
