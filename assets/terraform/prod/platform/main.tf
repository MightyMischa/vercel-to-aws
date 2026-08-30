# acme-prod (111111111111) - platform layer.
# Long-lived resources that must survive an env destroy: the image registry,
# the GitHub OIDC trust, and the ECS Express roles (the infrastructure role is
# immutable once a service uses it). Apply with AWS_PROFILE=acme-prod-tf.
#
# Prod has no §9.3 "destroy the env to stop paying" lever - that is a staging
# affordance and nothing here assumes it. The layer split is kept anyway,
# because the OTHER reason for it holds regardless: the ECS Express
# infrastructure role cannot be changed once a service references it, and the
# GitHub trust anchor is the thing a rebuild of the environment must not
# invalidate.

locals {
  account_id  = "111111111111"
  environment = "prod"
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

  # 60, not staging's 20, and the unit is the reason. The lifecycle rule matches
  # the tag PREFIX `prod-`, and one commit publishes THREE images under it:
  # prod-<sha>, prod-<sha>-migrate and prod-<sha>-dbtools. So 20 would be about
  # six commits of rollback depth, which is a weekend. 60 is twenty commits, and
  # a manifest of an image nobody pulls costs storage on the layers only.
  keep_images = 60
}

module "github_oidc" {
  source             = "../../modules/github-oidc"
  environment        = local.environment
  github_repository  = "acme-org/acme-app"
  github_environment = var.github_environment
  repository_arns = [
    module.ecr.app_repository_arn,
    module.ecr.buildcache_repository_arn,
  ]
}

module "ecs_express_roles" {
  source      = "../../modules/ecs-express-roles"
  environment = local.environment
}

# GitHub Actions runs `prisma migrate deploy` as a one-off Fargate task. The
# cluster / family / log-group names are the env layer's (main.tf there); they
# are patterns here so an env destroy does not orphan the role.
module "github_migrate_runtask" {
  source             = "../../modules/github-ecs-runtask-role"
  environment        = local.environment
  github_repository  = "acme-org/acme-app"
  github_environment = var.github_environment
  oidc_provider_arn  = module.github_oidc.oidc_provider_arn
  cluster_name       = "acme-${local.environment}"
  task_families      = ["acme-migrate-${local.environment}", "acme-dbtools-${local.environment}"]
  execution_role_arn = module.ecs_express_roles.execution_role_arn
  log_group_name     = "/acme/${local.environment}/migrate"
  ecr_repository_arns = [
    module.ecr.app_repository_arn,
  ]
}

# --- DNS (phase 6, P7) -------------------------------------------------------
#
# Moving example.com off All-Inkl is what unblocks ACM. app.example.com is a CNAME
# to Vercel, CAA lookups follow CNAMEs (RFC 8659 §3), and that target publishes
# four `0 issue` records naming sectigo, letsencrypt, globalsign and pki.goog -
# none of the names ACM is authorised by. example.com itself publishes no CAA at
# all, so in Route 53 the name becomes an ALIAS A record, the CAA lookup resolves
# against the CAA-free apex, and ACM issues.
#
# It also removes the standing cost: every record at All-Inkl is hand work, and
# ACM re-checks CAA at RENEWAL as well as issuance, so the arrangement has to
# keep holding rather than just hold once.
#
# Sequence, and none of it is reversible in a hurry:
#   1. this apply creates the zone AND every record, from the export
#   2. `terraform output dns_nameservers` gives the four to hand the registrar
#   3. scripts/aws/dns-parity-check.mjs proves old and new answer identically
#   4. only then does the delegation move, and it propagates for up to 48 h

resource "aws_route53_zone" "main" {
  count = var.dns_zone_enabled ? 1 : 0

  name    = var.dns_domain
  comment = "ACME apex zone. Records mirrored from the All-Inkl export; see terraform/prod/README.md."

  tags = {
    Name = var.dns_domain
  }
}

resource "aws_route53_record" "main" {
  for_each = var.dns_zone_enabled ? var.dns_records : {}

  zone_id = aws_route53_zone.main[0].zone_id
  name    = each.value.name
  type    = each.value.type
  ttl     = each.value.ttl
  records = each.value.values
}
