# The ACME web service as an ECS Express Mode gateway service: one resource
# that brings its own load balancer, HTTPS endpoint, target group, security
# groups, scaling and logging. That is the whole reason Express Mode was chosen
# (assessment §7.2) — the alternative is roughly 200 lines of ALB, listener,
# target group, scaling policy and health-check plumbing for a service that has
# one container.
#
# Deliberately started with exactly ONE task (min = max = 1). With a single
# task the in-memory rate limiter, `unstable_cache` and the middleware's own
# maintenance probe are correct behaviour rather than hidden bugs; they become
# real once a second task exists, which is what the AWS-adapter phase is for
# (assessment §11.2, phase 5). Do not raise max_task_count before then.
#
# The container connects to Postgres as `acme_app`, never as the master user:
# the master is rds_superuser and bypasses every row-level security policy. The
# password comes from Secrets Manager and is assembled into a URL at start by
# docker/app-entrypoint.sh, so rotating it does not need a new image or a
# second secret.

locals {
  # Secrets that live under acme/<environment>/<NAME> and are injected under
  # their own name. Everything here is required for the process to boot:
  # src/instrumentation.ts validates the first six and throws otherwise.
  secret_names = concat([
    "JWT_SECRET",
    "ADMIN_JWT_SECRET",
    "TOTP_TEMP_SECRET",
    "ADMIN_TOTP_TEMP_SECRET",
    "TRUSTED_DEVICE_SECRET",
    "IMPERSONATION_SECRET",
    "TOTP_ENCRYPTION_KEY",
    "CALENDAR_TOKEN_KEY",
    "INTERNAL_API_SECRET",
    "CRON_SECRET",
    "TELEMETRY_HMAC_SECRET",
    "MARKETING_INBOUND_SECRET",
  ], var.optional_secret_names)

  secret_arn_prefix = "arn:aws:secretsmanager:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:secret:acme/${var.environment}"
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

resource "aws_cloudwatch_log_group" "web" {
  name              = "/acme/${var.environment}/web"
  retention_in_days = var.log_retention_days
}

resource "aws_ecs_express_gateway_service" "web" {
  service_name = "acme-web-${var.environment}"
  cluster      = var.cluster_name

  execution_role_arn      = var.execution_role_arn
  infrastructure_role_arn = var.infrastructure_role_arn

  # The application process's own identity, separate from the execution role
  # above (which belongs to the ECS agent). Null while unset, so a service that
  # calls no AWS API keeps exactly the behaviour it had before this existed:
  # no credentials in the container at all.
  task_role_arn = var.task_role_arn != "" ? var.task_role_arn : null

  cpu    = var.cpu
  memory = var.memory

  # Readiness, not liveness: /api/health probes Postgres and answers 503 when
  # it cannot reach it, which is exactly when the load balancer should stop
  # sending traffic. /api/health/live deliberately does NOT go here — a task
  # with a broken database connection would keep receiving requests.
  health_check_path = var.health_check_path

  # These are attributes in the provider schema, not blocks: a single-element
  # list of an object each.
  network_configuration = [{
    subnets         = var.subnet_ids
    security_groups = var.security_group_ids
  }]

  scaling_target = [{
    min_task_count = var.task_count
    max_task_count = var.task_count
    # Required by the schema even when min == max, so scaling can never happen.
    auto_scaling_metric       = "AVERAGE_CPU"
    auto_scaling_target_value = 70
  }]

  primary_container {
    image          = var.image
    container_port = 3000

    aws_logs_configuration = [{
      log_group         = aws_cloudwatch_log_group.web.name
      log_stream_prefix = "web"
    }]

    dynamic "environment" {
      for_each = merge(
        {
          NODE_ENV = "production"
          PORT     = "3000"
          HOSTNAME = "0.0.0.0"

          # Read at call time by src/lib/base-url.ts, so it has to be present at
          # run time as well as baked into the client bundle at build time.
          NEXT_PUBLIC_APP_URL = var.app_url

          # docker/app-entrypoint.sh composes DATABASE_URL from these.
          PGHOST     = var.db_host
          PGPORT     = tostring(var.db_port)
          PGDATABASE = var.db_name
          PGUSER     = "acme_app"
          PGSSLMODE  = "require"
        },
        var.extra_environment,
      )
      content {
        name  = environment.key
        value = environment.value
      }
    }

    dynamic "secret" {
      for_each = toset(concat(local.secret_names, ["DATABASE_APP_PASSWORD"]))
      content {
        name = secret.value == "DATABASE_APP_PASSWORD" ? "PGPASSWORD" : secret.value
        # No version suffix: Secrets Manager resolves to AWSCURRENT, which is
        # what makes a rotation reach the next task without a Terraform change.
        value_from = "${local.secret_arn_prefix}/${secret.value}"
      }
    }
  }

  tags = { Name = "acme-web-${var.environment}" }
}
