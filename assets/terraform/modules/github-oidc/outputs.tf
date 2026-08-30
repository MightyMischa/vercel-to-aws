output "publisher_role_arn" {
  description = "Put this in the workflow's role-to-assume; it is not a secret."
  value       = aws_iam_role.publisher.arn
}

output "oidc_provider_arn" {
  value = aws_iam_openid_connect_provider.github.arn
}
