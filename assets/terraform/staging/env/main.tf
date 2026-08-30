# acme-staging (222222222222) — env layer.
# Everything that may be destroyed to save money when staging is idle: VPC,
# RDS, the migrate task, later Valkey, S3 uploads, CloudFront and the ECS
# Express service. Apply with AWS_PROFILE=acme-staging-tf.
#
# Phase 3 (assessment §11.2): network + database + the migration RunTask.
# Phase 4: the Express web service and its certificate.
# Phase 5: Valkey (rate-limit coordination), the uploads bucket and CloudFront.
# Phase 6: EventBridge Scheduler in front of the application's cron routes.
# Deliberately NOT here yet: SQS, and the worker that would take over the
# event-driven Inngest reminders (phase 7, after the cutover).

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

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# Registry URL and the ECS roles come from the platform layer; they survive an
# env destroy on purpose (terraform/README.md).
data "terraform_remote_state" "platform" {
  backend = "s3"
  config = {
    bucket = "acme-tfstate-222222222222-eu-central-1"
    key    = "platform/terraform.tfstate"
    region = "eu-central-1"
  }
}

# --- Network -----------------------------------------------------------------

module "network" {
  source      = "../../modules/network"
  environment = local.environment
  vpc_cidr    = "10.40.0.0/16"
}

# --- Database ----------------------------------------------------------------

module "db" {
  source             = "../../modules/rds-postgres"
  environment        = local.environment
  subnet_ids         = module.network.private_subnet_ids
  security_group_ids = [module.network.db_security_group_id]

  # Staging sizing (assessment §9.2): t4g.micro, 7-day PITR, destroyable.
  instance_class          = "db.t4g.micro"
  backup_retention_period = 7
  deletion_protection     = false
  skip_final_snapshot     = true
  org_daily_backup        = false
}

# The task execution role (platform layer) may read acme/staging/* secrets.
# The RDS-managed master secret lives outside that path (rds!db-…), so the
# grant for it is attached here, next to the database it belongs to.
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

# --- ECS: cluster + the migration task -------------------------------------
# The cluster is shared by the migrate RunTask (now) and the Express web
# service (phase 4).

resource "aws_ecs_cluster" "this" {
  name = "acme-${local.environment}"

  setting {
    name  = "containerInsights"
    value = "disabled" # ~ 3 $/month per cluster; nothing to look at yet
  }
}

resource "aws_cloudwatch_log_group" "migrate" {
  name              = "/acme/${local.environment}/migrate"
  retention_in_days = 30
}

# `prisma migrate deploy` as a one-off Fargate task. Image tag = the
# `staging-<sha>-migrate` the ECR workflow published for the commit being
# migrated; the RunTask workflow registers a new revision per commit, Terraform
# owns the family and the shape.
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
# Same secrets and network as the migrate task, but the `dbtools` image, which
# carries the full dependency tree, and a command that is always overridden.
resource "aws_ecs_task_definition" "dbtools" {
  family                   = "acme-dbtools-${local.environment}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "512"
  memory                   = "1024"
  execution_role_arn       = data.terraform_remote_state.platform.outputs.ecs_execution_role_arn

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

# --- Web service (phase 4) ---------------------------------------------------
# One task, one image, the readiness endpoint as health check. The image tag is
# a variable rather than "latest": a deploy is a Terraform change with a commit
# behind it, not a mutable pointer that nobody can attribute afterwards.

module "web" {
  source      = "../../modules/ecs-express-service"
  environment = local.environment

  cluster_name            = aws_ecs_cluster.this.name
  image                   = "${data.terraform_remote_state.platform.outputs.ecr_app_repository_url}:${var.web_image_tag}"
  execution_role_arn      = data.terraform_remote_state.platform.outputs.ecs_execution_role_arn
  infrastructure_role_arn = data.terraform_remote_state.platform.outputs.ecs_infrastructure_role_arn

  # The application's own identity. It grants exactly one thing: PutObject
  # under uploads/ in the bucket below. Everything else the container reaches
  # (Postgres, Valkey) is network-level, not IAM.
  task_role_arn = module.uploads.task_role_arn

  subnet_ids         = module.network.public_subnet_ids
  security_group_ids = [module.network.app_security_group_id]

  app_url = var.app_url
  db_host = module.db.address
  db_name = module.db.db_name

  # Was 1 until the AWS adapters landed (§11.2 phase 5). Raised to 2 on
  # 2026-08-28, and the precondition was MEASURED rather than assumed.
  #
  # What had to be true first: above one task the rate limiter's shared counter
  # is what stops the login and 2FA caps multiplying by the task count, and that
  # counter reaches ElastiCache Serverless through a STANDALONE ioredis client
  # while AWS documents the service as cluster-mode enabled. The code carried
  # that as an open assumption (src/lib/rate-limit-store-valkey.ts, "Cluster
  # mode - an assumption taken deliberately, unproven until measured").
  #
  # It is proven now. `/api/health` runs the limiter's own Lua script against a
  # disposable key rather than a PING, so its verdict is about EVAL, which is
  # the command that would fail on a redirect. On the first task carrying this
  # image it answered:
  #
  #   {"rateLimitBackend":"valkey","rateLimitStore":"ok", …}
  #
  # If that ever reads "fail", drop this back to 1 in the same change - a
  # broken shared counter at 2 tasks is a brute-force weakening, not a
  # performance problem.
  task_count = 2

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
    #   1. cache-handler.js namespaces every Valkey key with it (its
    #      `resolveNamespace`, and .env.example's "SHARED ISR CACHE" section),
    #      so the tasks of one deploy share a cache and a new deploy can never
    #      read the previous build's payloads.
    #   2. /api/health reports it as `version`. That chain is
    #      NEXT_PUBLIC_APP_VERSION -> CACHE_KEY_PREFIX -> VERCEL_GIT_COMMIT_SHA
    #      -> npm_package_version, and on ECS this is the ONLY rung that
    #      resolves: the Vercel variable does not exist here, and
    #      `npm_package_version` is unset because the image runs
    #      `node server.js` directly rather than through a package script.
    #
    # `var.web_image_tag`, not a bare sha and not a hand-written string: it is
    # the same value this module block interpolates into `image` above, so the
    # identity a task reports and the artefact it runs cannot drift. It also
    # makes "both tasks report the same version" a usable proof that both are
    # on the same cache namespace - see the two-task verification in
    # docs/operations/aws-staging-db-runbook.md.
    #
    # NEXT_PUBLIC_APP_VERSION is deliberately NOT set here. It is a
    # `NEXT_PUBLIC_` name, so only a build-time ARG+ENV before `next build`
    # inlines it into the CLIENT bundle; setting it at run time would change
    # this server-side field, take precedence over CACHE_KEY_PREFIX, and leave
    # the browser Sentry release exactly as unset as it is today.
    CACHE_KEY_PREFIX = var.web_image_tag

    # RLS is enforcing on this database (the kill switch is off), and the
    # per-query wrap is what actually emits the app.club_id / app.bypass_rls
    # GUCs the policies read. Without it every policy-bearing table answers
    # zero rows and the symptom is a login that reports invalid credentials —
    # documented as the re-enable prerequisite in
    # docs/operations/RLS-ACTIVATION-RUNBOOK.md (P0-9) and the reason
    # .env.example calls this a prerequisite rather than an optimisation.
    #
    # It pins one pooled connection per query (KAI-259). Acceptable here: one
    # task, a direct connection, no pooler in front. Revisit together with
    # RLS_REQUEST_TX before the task count goes above 1.
    RLS_AUTOWRAP = "on"

    # Cross-task rate-limit coordination. Harmless at one task and required
    # before there are two: without it every limiter is per-task and the
    # effective cap becomes limit x taskCount, which for adminLoginRateLimiter
    # is a brute-force weakening rather than a rounding error.
    # A missing/unreachable VALKEY_URL degrades to the in-memory store, so this
    # cannot take the app down (src/lib/rate-limit-store-valkey.ts).
    #
    # Setting it is NOT the same as proving it. AWS documents ElastiCache
    # Serverless as cluster-mode enabled and the store connects with ioredis'
    # standalone constructor, on the reasoning that one endpoint fronting one
    # virtual shard never emits a redirect. Nothing here measures that, and the
    # store degrades quietly if it is wrong - so the gate in
    # docs/operations/aws-staging-db-runbook.md ("Valkey - the gate") has to
    # come back green before the task count goes above 1.
    RATE_LIMIT_BACKEND = "valkey"
    VALKEY_URL         = module.valkey.url

    # Uploads go to S3 instead of the task filesystem. While this is unset each
    # caller keeps its pre-migration fallback, which is what let the code land
    # ahead of the infrastructure (src/lib/storage/object-store.ts).
    #
    # SET, on purpose, even though in stage 1 the read path is reachable only
    # through the CloudFront domain. putObject stores a RELATIVE
    # /<public_prefix>/<key> URL, and on app_domain - which still resolves to
    # the ALB - that path 404s: the Next.js server has no such route and
    # next.config.js declares no rewrite. Through the distribution the same
    # path is served by the /<public_prefix>/* behaviour straight from the
    # bucket, so the object IS retrievable, just not yet at the hostname a user
    # is on. `terraform output uploads_read_path` prints exactly that, with the
    # command that proves it.
    #
    # The alternative - leave it unset until CloudFront fronts traffic - is
    # worse in both directions: the drills route's pre-migration fallback is
    # Vercel Blob, which has no token on ECS and 500s on the write, and the
    # remaining callers fall back to the container filesystem, which does not
    # survive the task and is invisible to a second one. So the choice is
    # between "written, retrievable only via the CDN name" and "not written at
    # all", and the first is the one that keeps phase 5's success criterion
    # (an upload lands in S3 and is retrievable through CloudFront) provable
    # today rather than after the DNS switch.
    #
    # Because the stored URL is relative, that switch needs no data migration:
    # the day app_domain resolves to the distribution, every row already
    # written starts resolving through the same behaviour.
    UPLOADS_BUCKET = module.uploads.bucket_name

    # The SDK inside the container resolves its Region from the environment;
    # Fargate has no instance metadata to fall back on. Setting it explicitly
    # turns a possible "Region is missing" at the first upload into nothing.
    AWS_REGION = data.aws_region.current.region

    # Where the client IP comes from. BOTH values come from the one
    # cloudfront_in_front_of_alb flag and are written here together, never
    # apart: hops=1 with the trust flag still "false" is the combination the
    # review flagged as must-never-ship, because at hops=1 a two-entry
    # X-Forwarded-For that a client wrote is indistinguishable from a chain two
    # of our proxies appended. Read variables.tf for the full argument; the
    # short version is that these two settings describe one fact and a
    # divergence is a rate-limit bypass with no error anywhere.
    #
    # false (today): app_domain resolves to the ALB, which appends the client
    #                itself, so the LAST X-Forwarded-For entry is the client
    #                and CloudFront's header is just a string anyone can send.
    # true:          the DNS record points at the distribution AND the ALB no
    #                longer answers anything that did not come through it
    #                (origin_locked_to_cloudfront - the flag refuses to be true
    #                otherwise). The chain ends `…, <viewer>, <cloudfront-edge>`
    #                (hops=1), and the viewer-request function on the default
    #                behaviour writes CloudFront-Viewer-Address from the
    #                connection it terminated, which then wins outright.
    #
    # The third condition - that the distribution still WRITES and FORWARDS that
    # header - is not expressible here without a dependency cycle: module.cdn
    # takes its origin from module.web.endpoints, so reading a module.cdn output
    # back into this environment map would make the two modules wait on each
    # other. It is asserted on module.cdn's `viewer_address_forwarded` output
    # instead, whose precondition fails the PLAN rather than flipping a value -
    # a stronger guarantee, since no apply of this configuration succeeds while
    # it is broken.
    TRUSTED_PROXY_HOPS              = var.cloudfront_in_front_of_alb ? "1" : "0"
    TRUST_CLOUDFRONT_VIEWER_ADDRESS = var.cloudfront_in_front_of_alb ? "true" : "false"

    # Where Inngest is told to call back. Set unconditionally, because it
    # cannot fail a task start and it removes the one silent failure that
    # would otherwise appear at the moment inngest_secrets_uploaded flips:
    # `inngest/next` derives the registered serve URL from the request that
    # registered it (`options.serveOrigin || Host`, node_modules/inngest/next.js),
    # so which URL Inngest Cloud records would depend on whether that request
    # arrived at app_domain or - once the CDN fronts traffic and the origin
    # request policy drops the viewer's Host - at the ALB's own ka-….on.aws
    # name. Pinning it makes the registration deterministic instead.
    INNGEST_SERVE_ORIGIN = var.app_url

    # INNGEST_DEV is deliberately absent. It disables signature verification on
    # the serve endpoint, which is a public, CSRF-exempt route
    # (src/lib/csrf.ts, src/middleware.ts) — setting it here would be an open
    # endpoint, not a convenience.
  }

  # Third-party credentials are added here one at a time, each only after it
  # exists in Secrets Manager — a name without a secret fails the task start.
  #
  # The Inngest pair rides the same mechanism behind its own flag, because it
  # is the difference between "no scheduled job runs" and "the task does not
  # start". See variables.tf: `optional` here means "the operator opts in",
  # never "ECS tolerates a missing secret" — ECS has no such concept, it
  # resolves every entry before the container starts.
  optional_secret_names = concat(
    var.optional_secret_names,
    var.inngest_secrets_uploaded ? ["INNGEST_EVENT_KEY", "INNGEST_SIGNING_KEY"] : [],
  )
}

# --- Phase 5: cache, uploads, CDN --------------------------------------------
#
# Three resources that only make sense together, and one deliberate limit: the
# distribution has NO alias, so nothing a user is on today routes through it.
# app-staging.example.com still resolves to the ALB; the CDN is reachable only
# at its own *.cloudfront.net name, which is exactly enough to exercise it end
# to end without being able to break the working environment. Putting it in the
# live path is a separate operator step (certificate in us-east-1, DNS, then
# cloudfront_in_front_of_alb = true) - see modules/cloudfront/variables.tf.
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
}

module "uploads" {
  source      = "../../modules/s3-uploads"
  environment = local.environment

  cloudfront_distribution_arn = module.cdn.distribution_arn

  # Same value as module.cdn below, from the single declaration in
  # variables.tf. Neither module defaults it, so a divergence is a plan error
  # rather than an upload that lands where the CDN does not look.
  public_prefix = var.public_prefix
}

locals {
  # The CDN origin is the load balancer Express created. The resource does not
  # export the balancer itself, only the URL it publishes, and an origin takes
  # a hostname - the same shape the DNS output already needs.
  alb_domain_name = replace(one(module.web.endpoints), "https://", "")
}

module "cdn" {
  source      = "../../modules/cloudfront"
  environment = local.environment

  alb_domain_name                     = local.alb_domain_name
  uploads_bucket_regional_domain_name = module.uploads.bucket_regional_domain_name

  # The behaviour that makes uploads readable at all: /<public_prefix>/* goes
  # to the bucket, everything else to the app. Same variable module.uploads
  # writes under.
  public_prefix = var.public_prefix

  # Stage 1: no alias, no certificate. Both stay empty until the DNS switch.
  aliases             = var.cloudfront_aliases
  acm_certificate_arn = var.cloudfront_certificate_arn

  # The CloudFront half of origin isolation. While this is empty the header is
  # not sent at all, which is the only state in which the ALB listener rule may
  # still be the bare host-header match Express wrote. See
  # `origin_lockdown_commands` in outputs.tf for the operator half, and
  # variables.tf for why cloudfront_in_front_of_alb is chained to it.
  origin_verify_secret = var.origin_verify_secret
}

# --- Legacy uploads baked into the image -------------------------------------
#
# The failure this closes is latent and silent until the DNS switch, which is
# exactly why it is worth closing before the first apply rather than after.
#
# public/<public_prefix>/ is COMMITTED to the repository and the Dockerfile
# copies public/ into the runtime image (Dockerfile:115), so Next's static
# handler serves those files today at /<public_prefix>/<name>. Through the
# distribution that path never reaches Next at all - the /<public_prefix>/*
# behaviour sends it to the bucket - so on the day app_domain resolves to
# CloudFront every one of these stops resolving. It answers 403 rather than
# 404, because the bucket policy grants s3:GetObject and never s3:ListBucket,
# which makes it read like a permissions bug instead of a missing object.
#
# A Terraform-side path split cannot fix it: the app writes NEW team media
# under the same `teams/` key prefix (src/lib/storage/object-store.ts), so an
# ordered behaviour sending /<public_prefix>/teams/* back to the ALB would
# break every upload made after the cutover. The namespaces are identical, so
# the only separation available is per-object.
#
# So the objects are copied instead - by Terraform, not by an operator with a
# runbook step, because "one sync before the switch" is precisely the kind of
# step that gets skipped. The keys carry timestamps and the app never rewrites
# one, so there is no collision with anything putObject will later write, and
# the day the hostname moves the already-stored relative URLs keep resolving.
locals {
  # terraform/staging/env -> repo root. The set is read from the repository, so
  # it is by construction the same set the image bakes in.
  legacy_uploads_dir   = "${path.module}/../../../public/${var.public_prefix}"
  legacy_upload_files  = fileset(local.legacy_uploads_dir, "**")
  legacy_upload_bucket = module.uploads.bucket_name

  # No `svg` entry on purpose. An SVG is a script-bearing document, and after
  # the DNS switch /<public_prefix>/* is SAME-ORIGIN with the app - serving one
  # as image/svg+xml would be stored XSS. If one ever appears in this
  # directory, the precondition below stops the apply and asks for a human
  # decision rather than guessing a content type.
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

# --- Custom domain -----------------------------------------------------------
# The zone for example.com is hosted at All-Inkl (ns5/ns2.registrar.example), not in
# Route 53, so both the validation record and the record that points the name at
# the service are entered by hand there. Terraform owns the certificate; it
# cannot own the DNS.
#
# The name is app-staging.example.com, NOT staging.app.example.com, and that is a
# constraint rather than a preference: app.example.com is a CNAME to Vercel, and
# the name it points at publishes CAA records naming sectigo, pki.goog,
# globalsign and letsencrypt. CAA is inherited down the tree, so ACM is
# forbidden from issuing for anything under app.example.com and answers
# CAA_ERROR. A sibling of app.example.com inherits from example.com, which
# publishes no CAA at all.
#
# There is deliberately no aws_acm_certificate_validation resource: it blocks
# the apply until the record exists, which would make every unrelated apply hang
# on a human. Check the status with
#   aws acm describe-certificate --certificate-arn <arn> --query Certificate.Status
#
# Attaching the certificate to the listener is a separate step: the load
# balancer belongs to ECS Express Mode, not to this configuration.
resource "aws_acm_certificate" "app" {
  domain_name       = var.app_domain
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }

  tags = { Name = var.app_domain }
}

# --- Phase 6: scheduled jobs -------------------------------------------------
#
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
