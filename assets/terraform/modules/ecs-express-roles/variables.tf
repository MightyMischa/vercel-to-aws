variable "environment" {
  description = "ACME environment (staging | prod); scopes role names and the secret path acme/<environment>/*."
  type        = string
}
