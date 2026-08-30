# acme-prod (111111111111) - env layer.
# Network, database, the migration and gate task families, the ECS Express web
# service, Valkey, the uploads bucket and CloudFront.
# Apply with AWS_PROFILE=acme-prod-tf.
#
# This is NOT staging/env with the strings changed. The layer split is the same
# and most of the wiring is the same, because a production environment that
# differs from its rehearsal in ways nobody chose is the failure this whole
# directory exists to avoid. Everything below that DOES differ is marked
# "PROD:" and carries its reason. The list, in one place:
#
#   PROD: VPC CIDR 10.20.0.0/16, disjoint from staging's 10.40.0.0/16
#   PROD: db.t4g.small, 35-day PITR, deletion protection, final snapshot,
#         Backup=daily, maintenance-window changes
#   PROD: two web tasks
#   PROD: Container Insights on
#   PROD: 90-day web logs, 365-day migration logs
#   PROD: no aws_acm_certificate at all - CloudFront carries the only one, and
#         it lives in us-east-1 outside this configuration
#   PROD: deeper uploads-version retention, higher Valkey ceilings
#   PROD: no defaulted image tags (see variables.tf)
#
# And the one thing that is deliberately ABSENT rather than different: there is
# no seed anywhere in this root, no `pnpm db:seed` task family, and no
# fixture-loading RunTask. Production data arrives once, by dump and restore, at
# the cutover. A seed path that exists is a seed path that can be run.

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

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# Registry URL and the ECS roles come from the platform layer; they survive an
# env destroy on purpose (terraform/README.md).
data "terraform_remote_state" "platform" {
  backend = "s3"
  config = {
    bucket = "acme-tfstate-111111111111-eu-central-1"
    key    = "platform/terraform.tfstate"
    region = "eu-central-1"
  }
}

# --- Network -----------------------------------------------------------------
#
# PROD: 10.20.0.0/16, and the only thing that matters about the number is that
# it does not overlap staging's 10.40.0.0/16.
#
# Two VPCs with the same CIDR can never be peered and can never share a transit
# gateway - the route table has no way to express which 10.40.0.1 is meant, and
# AWS refuses the peering request outright rather than failing later. Nothing
# today needs that connection: prod and staging share no data by design, and the
# cutover moves a dump through S3 rather than over a wire. But it is a decision
# that can only be made once, at creation, and re-making it costs a re-created
# VPC with every subnet, security group, RDS instance and ECS service in it.
#
# The convention this establishes, so the next environment does not have to
# guess: prod 10.20/16, staging 10.40/16, sandbox 10.60/16. Twenty apart leaves
# room to split an environment into two VPCs without renumbering either
# neighbour.
module "network" {
  source      = "../../modules/network"
  environment = local.environment
  vpc_cidr    = "10.20.0.0/16"
}

# --- Database ----------------------------------------------------------------

module "db" {
  source             = "../../modules/rds-postgres"
  environment        = local.environment
  subnet_ids         = module.network.private_subnet_ids
  security_group_ids = [module.network.db_security_group_id]

  # PROD sizing (assessment 7.2): db.t4g.small, Single-AZ to start. The
  # production database is 11.6 MB; the instance class is chosen for headroom on
  # connections and burst credits, not for data volume.
  instance_class = "db.t4g.small"

  # PROD: 100 GiB autoscaling ceiling against staging's 50. Not because growth
  # is expected - it is a bound on how far an unnoticed write loop can take the
  # storage line before somebody looks, and 100 GiB of gp3 is still under
  # 10 $/month.
  max_allocated_storage = 100

  # PROD: Single-AZ to start, and a flag rather than a rebuild. See
  # variables.tf - `multi_az` is modifiable in place, so promoting it after
  # go-live keeps the endpoint, the identifier and the data.
  multi_az = var.db_multi_az

  # PROD: 35 days of PITR against staging's 7, which is the RDS maximum for
  # automated backups. The relevant recovery scenario is not a lost instance
  # (the org backup vault covers that below) but a bad migration or a bad
  # DELETE noticed late - and "noticed late" is exactly what a 7-day window
  # does not cover for a product used in weekly cycles by volunteer coaches.
  backup_retention_period = 35

  # PROD: on. Tags the instance Backup=daily, which is what the organisation
  # backup policy keys on to take 35-day vault copies (CLAUDE.md, AWS landing
  # zone). It is a SECOND mechanism, not a duplicate of PITR: automated backups
  # live with the instance and disappear with it, vault copies live in the
  # backup account and survive a deleted instance, a compromised prod account
  # and a mistaken final-snapshot skip.
  org_daily_backup = true

  # PROD: the two levers that make `terraform destroy` in this root refuse
  # rather than proceed. Staging sets both the other way so the 9.3 "destroy
  # the env to stop paying" lever works; here that lever does not exist and its
  # affordances should not either.
  #
  # deletion_protection makes RDS reject the delete API call - Terraform reports
  # it as an error on the resource rather than removing it from state.
  # skip_final_snapshot=false makes even an intentional, deprotected delete leave
  # acme-prod-final behind.
  deletion_protection = true
  skip_final_snapshot = false

  # PROD: false, where staging is true. A production modification is a
  # maintenance action, so it waits for Sun 03:00-04:00 UTC unless the operator
  # says otherwise in the command itself.
  apply_immediately = var.db_apply_immediately
}

# The task execution role (platform layer) may read acme/prod/* secrets. The
# RDS-managed master secret lives outside that path (rds!db-...), so the grant
# for it is attached here, next to the database it belongs to.
data "aws_iam_policy_document" "execution_read_db_master_secret" {
  statement {
    sid       = "ReadRdsMasterSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [module.db.master_user_secret_arn]
  }
}

resource "aws_iam_role_policy" "execution_read_db_master_secret" {
  name   = "read-rds-master-secret-${local.environment}"
  role   = element(split("/", data.terraform_remote_state.platform.outputs.ecs_execution_role_arn), 1)
  policy = data.aws_iam_policy_document.execution_read_db_master_secret.json
}

# --- ECS: cluster + the one-off task families --------------------------------

resource "aws_ecs_cluster" "this" {
  name = "acme-${local.environment}"

  # PROD: on, where staging turns it off to save ~3 $/month. See variables.tf.
  setting {
    name  = "containerInsights"
    value = var.container_insights
  }
}

# PROD: 365 days, against staging's 30. This group carries the output of every
# `prisma migrate deploy` and every database gate ever run against production
# data - it is the record of what changed the schema and when, and it is a few
# kilobytes per run. Staging's 30 days is a cost decision about noise; this is
# not the same log.
resource "aws_cloudwatch_log_group" "migrate" {
  name              = "/acme/${local.environment}/migrate"
  retention_in_days = 365
}

# `prisma migrate deploy` as a one-off Fargate task. Image tag = the
# `prod-<sha>-migrate` published for the commit being migrated; the RunTask
# workflow registers a new revision per commit, Terraform owns the family and
# the shape.
resource "aws_ecs_task_definition" "migrate" {
  family                   = "acme-migrate-${local.environment}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = data.terraform_remote_state.platform.outputs.ecs_execution_role_arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = "migrate"
      image     = "${data.terraform_remote_state.platform.outputs.ecr_app_repository_url}:${var.migrate_image_tag}"
      essential = true
      # ENTRYPOINT assembles DATABASE_URL from these at start
      # (docker/migrate-entrypoint.sh); the password never appears in a
      # definition, a log line or the state.
      environment = [
        { name = "PGHOST", value = module.db.address },
        { name = "PGPORT", value = tostring(module.db.port) },
        { name = "PGDATABASE", value = module.db.db_name },
        { name = "PGSSLMODE", value = "require" },
      ]
      secrets = [
        { name = "PGUSER", valueFrom = "${module.db.master_user_secret_arn}:username::" },
        { name = "PGPASSWORD", valueFrom = "${module.db.master_user_secret_arn}:password::" },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.migrate.name
          awslogs-region        = data.aws_region.current.region
          awslogs-stream-prefix = "migrate"
        }
      }
    }
  ])

  lifecycle {
    # The RunTask workflow registers revisions with newer image tags; Terraform
    # must not "correct" them back on the next apply.
    ignore_changes = [container_definitions]
  }
}

# The repository's own database gates and probes, runnable inside the VPC (the
# only place the instance is reachable from): check-rls-coverage,
# check-app-role-grants, check-migration-preflight and the cross-tenant probe.
#
# Carried over from staging deliberately, and it is not a staging affordance: it
# is also the only way to run scripts/aws/bootstrap-app-role.mjs, which creates
# the acme_app role the web service connects as. Without this family there is
# no path from a fresh RDS instance to a service that can log in, short of an
# operator with a bastion.
# The dbtools task's own identity, distinct from the execution role above.
# It exists for exactly one job - reading a production dump out of the state
# bucket during the cutover - and it is scoped to that: GetObject, one prefix,
# one bucket. `restore/` is deliberately in the STATE bucket rather than the
# uploads bucket: uploads is fronted by CloudFront, and a database dump does not
# belong behind a CDN even for the minutes it exists.
data "aws_iam_policy_document" "dbtools_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "dbtools_read_restore" {
  statement {
    sid       = "ReadRestoreDump"
    actions   = ["s3:GetObject"]
    resources = ["arn:aws:s3:::${var.state_bucket}/restore/*"]
  }
  statement {
    sid       = "DecryptWithStateKey"
    actions   = ["kms:Decrypt"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${data.aws_region.current.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "dbtools" {
  name               = "acme-ecs-dbtools-${local.environment}"
  assume_role_policy = data.aws_iam_policy_document.dbtools_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy" "dbtools_read_restore" {
  name   = "read-restore-dump"
  role   = aws_iam_role.dbtools.id
  policy = data.aws_iam_policy_document.dbtools_read_restore.json
}

resource "aws_ecs_task_definition" "dbtools" {
  family                   = "acme-dbtools-${local.environment}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "512"
  memory                   = "1024"
  execution_role_arn       = data.terraform_remote_state.platform.outputs.ecs_execution_role_arn
  task_role_arn            = aws_iam_role.dbtools.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = "dbtools"
      image     = "${data.terraform_remote_state.platform.outputs.ecr_app_repository_url}:${var.dbtools_image_tag}"
      essential = true
      environment = [
        { name = "PGHOST", value = module.db.address },
        { name = "PGPORT", value = tostring(module.db.port) },
        { name = "PGDATABASE", value = module.db.db_name },
        { name = "PGSSLMODE", value = "require" },
      ]
      secrets = [
        { name = "PGUSER", valueFrom = "${module.db.master_user_secret_arn}:username::" },
        { name = "PGPASSWORD", valueFrom = "${module.db.master_user_secret_arn}:password::" },
        # scripts/aws/bootstrap-app-role.mjs applies this to the database; the
        # value is generated by scripts/aws/create-app-secrets.mjs and read by
        # nothing else.
        { name = "DATABASE_APP_PASSWORD", valueFrom = "arn:aws:secretsmanager:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:secret:acme/${local.environment}/DATABASE_APP_PASSWORD" },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.migrate.name
          awslogs-region        = data.aws_region.current.region
          awslogs-stream-prefix = "dbtools"
        }
      }
    }
  ])

  lifecycle {
    ignore_changes = [container_definitions]
  }
}

# --- Web service -------------------------------------------------------------

module "web" {
  source      = "../../modules/ecs-express-service"
  environment = local.environment

  cluster_name            = aws_ecs_cluster.this.name
  image                   = "${data.terraform_remote_state.platform.outputs.ecr_app_repository_url}:${var.web_image_tag}"
  execution_role_arn      = data.terraform_remote_state.platform.outputs.ecs_execution_role_arn
  infrastructure_role_arn = data.terraform_remote_state.platform.outputs.ecs_infrastructure_role_arn

  # The application's own identity. It grants exactly one thing: PutObject under
  # uploads/ in the bucket below. Everything else the container reaches
  # (Postgres, Valkey) is network-level, not IAM.
  task_role_arn = module.uploads.task_role_arn

  subnet_ids         = module.network.public_subnet_ids
  security_group_ids = [module.network.app_security_group_id]

  app_url = var.app_url
  db_host = module.db.address
  db_name = module.db.db_name

  # 0.5 vCPU / 1 GB per task, identical to staging. Deliberately NOT rounded up
  # for prod: staging is the only place this image's memory profile has ever
  # been observed, and copying the observed shape is worth more than a guess
  # with a bigger number in it. It is also exactly what assessment 9.2 prices.
  cpu    = 512
  memory = 1024

  # PROD: two. See variables.tf for what that requires and what it buys.
  task_count = var.task_count

  # PROD: 90 days against staging's 30. Long enough that an incident found at
  # the end of a quarter still has its request logs.
  log_retention_days = 90

  extra_environment = {
    # Which transport src/lib/email.ts uses. It is NOT set anywhere else, and
    # its code default is "console" (src/lib/email.ts:131) - so without this the
    # environment starts, /api/health stays green, and every invitation,
    # password reset and RSVP mail is written to a log line instead of being
    # sent. Nothing reports that as a failure.
    #
    # Derived from optional_secret_names rather than hardcoded, because
    # getResendClient() THROWS when EMAIL_PROVIDER=resend and RESEND_API_KEY is
    # absent (src/lib/email.ts:65). Tying the two together means the transport
    # flips to resend in the same apply that injects the key, and can never be
    # on without it.
    EMAIL_PROVIDER = contains(var.optional_secret_names, "RESEND_API_KEY") ? "resend" : "console"

    # Build identity. ONE string with TWO consumers, which is exactly why it is
    # set here rather than baked into the image:
    #
    #   1. cache-handler.js namespaces every Valkey key with it, so the tasks of
    #      one deploy share a cache and a new deploy can never read the previous
    #      build's payloads.
    #   2. /api/health reports it as `version`. On ECS this is the only rung of
    #      the NEXT_PUBLIC_APP_VERSION -> CACHE_KEY_PREFIX -> VERCEL_GIT_COMMIT_SHA
    #      -> npm_package_version chain that resolves.
    #
    # At two tasks the first consumer stops being theoretical: "both tasks
    # report the same version" is the usable proof that both are on the same
    # cache namespace.
    CACHE_KEY_PREFIX = var.web_image_tag

    # RLS is enforcing on this database and the per-query wrap is what actually
    # emits the app.club_id / app.bypass_rls GUCs the policies read. Without it
    # every policy-bearing table answers zero rows, and the symptom is a login
    # that reports invalid credentials
    # (docs/operations/RLS-ACTIVATION-RUNBOOK.md, P0-9).
    #
    # It pins one pooled connection per query (KAI-259), which is the one thing
    # about it that changes at two tasks. The arithmetic, since it is the
    # question this raises: PG_CONNECTION_LIMIT below caps each task's Prisma
    # pool at 10, so the ceiling is 2 x 10 = 20 plus the migrate/dbtools tasks,
    # against roughly 225 max_connections on a 2 GiB db.t4g.small. Three orders
    # of task growth would be needed before that is the binding constraint.
    RLS_AUTOWRAP = "on"

    # Pinned rather than left to the entrypoint's default (10, in
    # docker/app-entrypoint.sh), so the number above is a fact of this
    # configuration and not of a shell script's fallback.
    PG_CONNECTION_LIMIT = "10"

    # Cross-task rate-limit coordination. At two tasks this stops being optional
    # in any sense: without it every limiter is per-task and the effective cap
    # becomes limit x taskCount, which for adminLoginRateLimiter is a
    # brute-force weakening. A missing or unreachable VALKEY_URL degrades to the
    # in-memory store rather than failing (src/lib/rate-limit-store-valkey.ts) -
    # which is why setting it is not the same as proving it, and why
    # `terraform output two_task_preconditions` exists.
    RATE_LIMIT_BACKEND = "valkey"
    VALKEY_URL         = module.valkey.url

    # Uploads go to S3 instead of the task filesystem. While this is unset each
    # caller keeps its pre-migration fallback - the container filesystem, which
    # does not survive the task and is invisible to the second one, or Vercel
    # Blob, which has no token here and 500s on the write. Both are worse than
    # "stored, and readable at the CDN name" (src/lib/storage/object-store.ts).
    #
    # The stored URL is RELATIVE, so the day app_domain resolves to the
    # distribution every row already written starts resolving through the same
    # behaviour - no data migration at the cutover.
    UPLOADS_BUCKET = module.uploads.bucket_name

    # The SDK inside the container resolves its Region from the environment;
    # Fargate has no instance metadata to fall back on. Setting it explicitly
    # turns a possible "Region is missing" at the first upload into nothing.
    AWS_REGION = data.aws_region.current.region

    # Where the client IP comes from. BOTH values come from the one
    # cloudfront_in_front_of_alb flag and are written here together, never
    # apart - see variables.tf. The third condition, that the distribution still
    # WRITES and FORWARDS the header, is not expressible here without a
    # dependency cycle (module.cdn takes its origin from module.web.endpoints);
    # it is asserted on module.cdn's `viewer_address_forwarded` output instead,
    # whose precondition fails the PLAN rather than flipping a value.
    TRUSTED_PROXY_HOPS              = var.cloudfront_in_front_of_alb ? "1" : "0"
    TRUST_CLOUDFRONT_VIEWER_ADDRESS = var.cloudfront_in_front_of_alb ? "true" : "false"

    # Where Inngest is told to call back. Set unconditionally: it cannot fail a
    # task start, and it removes the one silent failure that would otherwise
    # appear the moment inngest_secrets_uploaded flips - `inngest/next` derives
    # the registered serve URL from the request that registered it
    # (`options.serveOrigin || Host`), and once the CDN fronts traffic the origin
    # request policy drops the viewer's Host, so which URL Inngest Cloud records
    # would depend on where the registration request happened to land.
    INNGEST_SERVE_ORIGIN = var.app_url

    # INNGEST_DEV is deliberately absent. It disables signature verification on
    # the serve endpoint, which is a public, CSRF-exempt route
    # (src/lib/csrf.ts, src/middleware.ts) - setting it here would be an open
    # endpoint, not a convenience.
  }

  # Third-party credentials are added one at a time, each only after it exists
  # in Secrets Manager - a name without a secret fails the task start. See
  # `terraform output secrets_before_go_live` for the set this environment needs
  # before it can carry real users, and what breaks per missing name.
  optional_secret_names = concat(
    var.optional_secret_names,
    var.inngest_secrets_uploaded ? ["INNGEST_EVENT_KEY", "INNGEST_SIGNING_KEY"] : [],
  )
}

# --- Cache, uploads, CDN -----------------------------------------------------
#
# The three reference each other in a ring at the MODULE level, which is fine
# because the resources do not: the task role and the bucket depend on nothing
# here, the distribution depends on the load balancer and the bucket, and only
# the bucket POLICY depends on the distribution.

module "valkey" {
  source      = "../../modules/valkey"
  environment = local.environment

  vpc_id                = module.network.vpc_id
  subnet_ids            = module.network.private_subnet_ids
  app_security_group_id = module.network.app_security_group_id

  # PROD: higher ceilings than staging's 1 GB / 5000 ECPU, and they are ceilings
  # rather than reservations - ElastiCache Serverless bills stored GB-hours and
  # ECPUs actually consumed, with a 100 MB floor either way. So raising them
  # does not raise the bill; it raises the blast radius of a runaway, which is
  # the only reason to keep them finite at all.
  #
  # 5 GB because prod carries a real ISR cache alongside the rate-limit
  # keyspace, and cache-handler.js stores rendered payloads rather than
  # counters. 15000 ECPU because two tasks with real traffic is the first time
  # this store sees concurrent load at all.
  max_data_storage_gb = 5
  max_ecpu_per_second = 15000
}

module "uploads" {
  source      = "../../modules/s3-uploads"
  environment = local.environment

  cloudfront_distribution_arn = module.cdn.distribution_arn

  # Same value as module.cdn below, from the single declaration in variables.tf.
  # Neither module defaults it, so a divergence is a plan error rather than an
  # upload that lands where the CDN does not look.
  public_prefix = var.public_prefix

  # PROD: 90 days against staging's 30. These are athlete and club photographs;
  # the recoverable window for "the wrong file overwrote the right one" should
  # outlast a season break, and superseded versions of media that the app never
  # rewrites are a rounding error on the storage line.
  noncurrent_version_retention_days = 90
}

locals {
  # The CDN origin is the load balancer Express created. The resource does not
  # export the balancer itself, only the URL it publishes, and an origin takes a
  # hostname - the same shape the DNS output already needs.
  alb_domain_name = replace(one(module.web.endpoints), "https://", "")
}

module "cdn" {
  source      = "../../modules/cloudfront"
  environment = local.environment

  alb_domain_name                     = local.alb_domain_name
  uploads_bucket_regional_domain_name = module.uploads.bucket_regional_domain_name

  # The behaviour that makes uploads readable at all: /<public_prefix>/* goes to
  # the bucket, everything else to the app. Same variable module.uploads writes
  # under.
  public_prefix = var.public_prefix

  # One switch, both halves. Empty until custom_domain_enabled - the
  # distribution is then reachable only at its own *.cloudfront.net name, which
  # is enough to verify every behaviour end to end while app.example.com is still
  # served by Vercel and nothing a user is on depends on this.
  #
  # The module's own validation refuses an alias without a certificate, and
  # refuses a certificate that is not in us-east-1.
  aliases             = var.custom_domain_enabled ? [var.app_domain] : []
  acm_certificate_arn = var.custom_domain_enabled ? var.cloudfront_certificate_arn : ""

  # The CloudFront half of origin isolation. While this is empty the header is
  # not sent at all, which is the only state in which the ALB listener rule may
  # still be the bare host-header match Express wrote. See
  # `origin_lockdown_commands` in outputs.tf for the operator half.
  origin_verify_secret = var.origin_verify_secret
}

# --- No ALB certificate in this configuration, on purpose --------------------
#
# staging/env owns an aws_acm_certificate in eu-central-1 for
# app-staging.example.com, because staging pointed its DNS at the LOAD BALANCER
# first and reached CloudFront later. Prod does not repeat that sequence, and so
# does not need that certificate. Two independent reasons, either one sufficient:
#
#   1. It could not be issued anyway. The CAA obstruction described in
#      variables.tf attaches to the NAME, not to the Region or the service, so
#      an eu-central-1 request for app.example.com fails with the same CAA_ERROR
#      as a us-east-1 one. Creating it would produce a certificate resource that
#      sits in PENDING_VALIDATION forever and reads, to the next person, like a
#      DNS record somebody forgot to enter.
#
#   2. Nothing would consume it. CloudFront reaches the ALB at the ALB's OWN
#      ka-....on.aws name and sends that name as Host - the default behaviour's
#      origin request policy is allExcept-Host, so the viewer's Host never
#      reaches the origin (modules/cloudfront/main.tf spells out why, and why
#      the app's redirects do not pay for it). The Express listener rule already
#      matches that name, and the ALB already terminates TLS with the
#      certificate Express gave it. app.example.com therefore only ever has to be
#      valid at the EDGE, which is a us-east-1 certificate on the distribution.
#
# So production has exactly one certificate, it is in us-east-1, it is not owned
# by this configuration (a provider alias cannot be conditional - variables.tf),
# and it arrives as `cloudfront_certificate_arn`. The consequence worth stating:
# `terraform output dns_records_to_create` prints ONE record for prod where
# staging printed two.

# --- Legacy uploads baked into the image -------------------------------------
#
# public/<public_prefix>/ is COMMITTED to the repository and the Dockerfile
# copies public/ into the runtime image, so Next's static handler serves those
# files today at /<public_prefix>/<name>. Through the distribution that path
# never reaches Next at all - the /<public_prefix>/* behaviour sends it to the
# bucket - so on the day app_domain resolves to CloudFront every one of these
# stops resolving. It answers 403 rather than 404, because the bucket policy
# grants s3:GetObject and never s3:ListBucket, which makes it read like a
# permissions bug instead of a missing object.
#
# A Terraform-side path split cannot fix it: the app writes NEW team media under
# the same `teams/` key prefix (src/lib/storage/object-store.ts), so an ordered
# behaviour sending /<public_prefix>/teams/* back to the ALB would break every
# upload made after the cutover. The namespaces are identical, so the only
# separation available is per-object.
#
# So the objects are copied by Terraform rather than by an operator with a
# runbook step, because "one sync before the switch" is precisely the kind of
# step that gets skipped - and on prod the thing it breaks is a club's own
# crest, in front of that club.
locals {
  # terraform/prod/env -> repo root. The set is read from the repository, so it
  # is by construction the same set the image bakes in.
  legacy_uploads_dir   = "${path.module}/../../../public/${var.public_prefix}"
  legacy_upload_files  = fileset(local.legacy_uploads_dir, "**")
  legacy_upload_bucket = module.uploads.bucket_name

  # No `svg` entry on purpose. An SVG is a script-bearing document, and after
  # the DNS switch /<public_prefix>/* is SAME-ORIGIN with the app - serving one
  # as image/svg+xml would be stored XSS. If one ever appears in this directory,
  # the precondition below stops the apply and asks for a human decision rather
  # than guessing a content type.
  legacy_upload_content_types = {
    jpg  = "image/jpeg"
    jpeg = "image/jpeg"
    png  = "image/png"
    gif  = "image/gif"
    webp = "image/webp"
  }
}

resource "aws_s3_object" "legacy_uploads" {
  for_each = local.legacy_upload_files

  bucket = local.legacy_upload_bucket
  key    = "${var.public_prefix}/${each.value}"
  source = "${local.legacy_uploads_dir}/${each.value}"

  # Without this the object is replaced on every apply; with it, only a changed
  # file is.
  etag = filemd5("${local.legacy_uploads_dir}/${each.value}")

  content_type = lookup(local.legacy_upload_content_types, lower(regex("[^.]*$", each.value)), null)

  # Same value the app writes (IMMUTABLE_CACHE_CONTROL in
  # src/lib/storage/object-store.ts), and the same statement the
  # /<public_prefix>/* behaviour's CachingOptimized policy honours.
  cache_control = "public, max-age=31536000, immutable"

  lifecycle {
    precondition {
      condition     = contains(keys(local.legacy_upload_content_types), lower(regex("[^.]*$", each.value)))
      error_message = "public/${var.public_prefix}/${each.value} has no known content type. Add its extension to local.legacy_upload_content_types - deliberately, since S3 would otherwise serve it as binary/octet-stream and an executable type here is same-origin with the app after the DNS switch."
    }
  }
}

# --- Scheduled jobs ----------------------------------------------------------
#
# Ported from staging on 2026-08-29, because prod had NOTHING here: no cron log
# group, no task definition, no schedules. The cutover would have moved the
# application onto an environment where not one scheduled job runs, and nothing
# would have said so - a missing cron is silent by construction.
#
# Identical to staging apart from what local.environment resolves to. Keep it
# that way: the point of P1 was jobs AFTER the cutover, and staging was only
# ever where that was proven.

# Nothing has been running the application's scheduled work since it left
# Vercel. `vercel.json` lost its `crons` array (commit ade1397c3) on the
# assumption that Inngest had taken them over, and Inngest registers zero
# functions in every environment (see `inngest_secrets_uploaded` in
# variables.tf for why). EventBridge Scheduler is the replacement, and it does
# not depend on a third party being reachable.
#
# It replaces the CRON schedules only. The Inngest reminder pipeline - event
# reminders, RPE nudges, CRM task reminders, assigned-training reminders - is
# event-driven with `sleepUntil` and `cancelOn`; a scheduler cannot express
# "wake 24 h before this specific event unless it moved", so those stay dark
# until phase 7.

resource "aws_cloudwatch_log_group" "cron" {
  name              = "/acme/${local.environment}/cron"
  retention_in_days = 30
}

# One topic for operational alarms, created here because there was none. The
# cron alarms are its first subscribers; phase 7 can reuse it rather than
# inventing a second.
resource "aws_sns_topic" "ops_alerts" {
  name         = "acme-ops-alerts-${local.environment}"
  display_name = "ACME ops alerts ${local.environment}"
}

resource "aws_sns_topic_subscription" "ops_alerts_email" {
  count     = var.ops_alert_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.ops_alerts.arn
  protocol  = "email"
  endpoint  = var.ops_alert_email
}

# The task every schedule runs. It is the `dbtools` image because that is the
# only one carrying `scripts/` - the runtime image is a Next standalone build
# with no arbitrary entrypoints, and the migrate image is a lean Prisma CLI.
#
# The container calls the application over its PUBLIC url rather than importing
# the job code: the work lives in src/lib/cron/*.ts behind `@/` path aliases and
# is only ever compiled as part of the Next build, so there is no plain-JS
# entrypoint to import. The routes, by contrast, are deployed, CRON_SECRET-gated
# and are the exact path production exercised on Vercel for a year.
#
# NO ignore_changes here, unlike migrate and dbtools: nothing outside Terraform
# registers revisions of this family, so the pinned revision below is always the
# right one. That is deliberate - RunTask against a FAMILY takes the newest
# ACTIVE revision, which is how acme-dbtools-staging went stale and failed as
# an empty log stream.
resource "aws_ecs_task_definition" "cron" {
  family                   = "acme-cron-${local.environment}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = data.terraform_remote_state.platform.outputs.ecs_execution_role_arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = "cron"
      image     = "${data.terraform_remote_state.platform.outputs.ecr_app_repository_url}:${var.dbtools_image_tag}"
      essential = true
      # Overridden per schedule; this default makes a bare RunTask do the
      # cheapest useful thing rather than nothing.
      command = ["node", "scripts/aws/run-cron-job.mjs", "db-role-check"]
      environment = [
        { name = "APP_BASE_URL", value = var.app_url },
        # Below the load balancer's 350 s idle timeout, so the client gives up
        # first and the log line says so, instead of the ALB cutting the
        # connection and the task reporting a bare network error.
        { name = "CRON_HTTP_TIMEOUT_MS", value = "340000" },
      ]
      secrets = [
        { name = "CRON_SECRET", valueFrom = "arn:aws:secretsmanager:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:secret:acme/${local.environment}/CRON_SECRET" },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.cron.name
          awslogs-region        = data.aws_region.current.region
          awslogs-stream-prefix = "cron"
        }
      }
    }
  ])
}

module "cron" {
  source      = "../../modules/cron-scheduler"
  environment = local.environment
  tags        = local.tags

  cluster_arn                = aws_ecs_cluster.this.arn
  task_definition_arn        = aws_ecs_task_definition.cron.arn
  task_definition_family_arn = aws_ecs_task_definition.cron.arn_without_revision
  container_name             = "cron"
  pass_role_arns             = [data.terraform_remote_state.platform.outputs.ecs_execution_role_arn]

  # Public subnets with a public IP, like the migrate and dbtools RunTasks: the
  # VPC has no NAT gateway, and the task needs egress to ECR for its image and
  # to the application's own public URL for the job itself.
  subnet_ids         = module.network.public_subnet_ids
  security_group_ids = [module.network.app_security_group_id]
  assign_public_ip   = true

  log_group_name  = aws_cloudwatch_log_group.cron.name
  alarm_topic_arn = aws_sns_topic.ops_alerts.arn
  schedules       = var.cron_schedules
}
