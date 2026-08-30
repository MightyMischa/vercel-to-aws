output "infrastructure_role_arn" {
  value = aws_iam_role.infrastructure.arn
}

output "execution_role_arn" {
  value = aws_iam_role.execution.arn
}
