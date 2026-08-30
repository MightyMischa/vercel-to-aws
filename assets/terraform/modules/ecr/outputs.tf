output "app_repository_arn" {
  value = aws_ecr_repository.app.arn
}

output "app_repository_url" {
  value = aws_ecr_repository.app.repository_url
}

output "buildcache_repository_arn" {
  value = aws_ecr_repository.buildcache.arn
}

output "buildcache_repository_url" {
  value = aws_ecr_repository.buildcache.repository_url
}
