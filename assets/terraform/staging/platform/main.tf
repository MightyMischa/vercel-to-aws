# acme-staging (222222222222) — platform layer.
# Long-lived resources that must survive an env destroy: the image registry,
# the GitHub OIDC trust, and the ECS Express roles (the infrastructure role is
# immutable once a service uses it). Apply with AWS_PROFILE=acme-staging-tf.

locals {
  account_id  = "222222222222"
  environment = "staging"
  tags = {
    Environment = local.environment
    Project     = "acme"
    Owner       = "platform-team"
  }
}

provider "aws" {
  region              = "eu-central-1"
  allowed_account_ids = [local.account_id]

  default_tags {
    tags = local.tags
  }
}

module "ecr" {
  source      = "../../modules/ecr"
  name        = "acme"
  environment = local.environment
}

module "github_oidc" {
  source             = "../../modules/github-oidc"
  environment        = local.environment
  github_repository  = "acme-org/acme-app"
  github_environment = "staging"
  repository_arns = [
    module.ecr.app_repository_arn,
    module.ecr.buildcache_repository_arn,
  ]
}

module "ecs_express_roles" {
  source      = "../../modules/ecs-express-roles"
  environment = local.environment
}

# Phase 3: GitHub Actions runs `prisma migrate deploy` as a one-off Fargate
# task. The cluster / family / log-group names are the env layer's (main.tf
# there); they are patterns here so an env destroy does not orphan the role.
module "github_migrate_runtask" {
  source             = "../../modules/github-ecs-runtask-role"
  environment        = local.environment
  github_repository  = "acme-org/acme-app"
  github_environment = "staging"
  oidc_provider_arn  = module.github_oidc.oidc_provider_arn
  cluster_name       = "acme-${local.environment}"
  task_families      = ["acme-migrate-${local.environment}", "acme-dbtools-${local.environment}"]
  execution_role_arn = module.ecs_express_roles.execution_role_arn
  log_group_name     = "/acme/${local.environment}/migrate"
  ecr_repository_arns = [
    module.ecr.app_repository_arn,
  ]
}
