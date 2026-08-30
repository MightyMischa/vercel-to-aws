output "ecr_app_repository_url" {
  value = module.ecr.app_repository_url
}

output "ecr_buildcache_repository_url" {
  value = module.ecr.buildcache_repository_url
}

output "github_publisher_role_arn" {
  description = "role-to-assume for .github/workflows/ecr-publish-staging.yml"
  value       = module.github_oidc.publisher_role_arn
}

output "ecs_infrastructure_role_arn" {
  value = module.ecs_express_roles.infrastructure_role_arn
}

output "ecs_execution_role_arn" {
  value = module.ecs_express_roles.execution_role_arn
}

output "github_migrate_role_arn" {
  description = "role-to-assume for the migration RunTask workflow"
  value       = module.github_migrate_runtask.role_arn
}
