variable "migrate_image_tag" {
  description = "Tag of the migrate image in the acme ECR repository for the FIRST task-definition revision (staging-<sha>-migrate, published by .github/workflows/ecr-publish-staging.yml). Later revisions are registered by the RunTask workflow."
  type        = string
  default     = "staging-971ea0ab6ee5392612b5fc0b777879ef6afb935e-migrate"

  validation {
    condition     = can(regex("^staging-[0-9a-f]{40}-migrate$", var.migrate_image_tag))
    error_message = "migrate_image_tag must look like staging-<40-hex-sha>-migrate."
  }
}

# THIS DEFAULT GOES STALE, AND IT FAILS LATE. A pinned tag survives in the task
# definition across every apply that does not pass the variable, and the ECR
# lifecycle rule keeps only the last 20 `staging-*` images - three per commit, so
# roughly six commits. Once the pinned image is pruned, `run-task` starts, sits
# in PENDING for a minute or two, and stops with
#
#   CannotPullContainerError: pull image manifest has been retried 7 time(s):
#   ... :staging-<old-sha>-dbtools: not found
#
# and an EMPTY log stream, which reads like "the probe produced no output"
# rather than "the probe never ran". That is what happened on 2026-08-28 while
# verifying phase 5, on the first dbtools run after several deploys that passed
# only web_image_tag and migrate_image_tag.
#
# So: pass it. Every apply that moves the service should move this too, with the
# SAME sha - the gates are meant to run against the image the service runs.
#
#   terraform apply -var web_image_tag=staging-$SHA \
#                   -var migrate_image_tag=staging-$SHA-migrate \
#                   -var dbtools_image_tag=staging-$SHA-dbtools
#
# The default below is only the bootstrap value for a fresh environment.
variable "dbtools_image_tag" {
  description = "Tag of the dbtools image (staging-<sha>-dbtools) for the FIRST revision of the gate/probe task. Pass it on every apply that moves web_image_tag: a stale pin fails as CannotPullContainerError with an empty log stream."
  type        = string
  default     = "staging-0f755840c7b57c9a98de37bcbdc32acc89f2aa64-dbtools"

  validation {
    condition     = can(regex("^staging-[0-9a-f]{40}-dbtools$", var.dbtools_image_tag))
    error_message = "dbtools_image_tag must look like staging-<40-hex-sha>-dbtools."
  }
}

variable "web_image_tag" {
  description = "Tag of the runtime image the web service runs (staging-<sha>). Bump it to deploy; the ECR workflow publishes the tag for every commit that touches the image inputs."
  type        = string
  default     = "staging-41deb88c0031c2e481b6bc3f95f3aea2e99c3ed8"

  validation {
    condition     = can(regex("^staging-[0-9a-f]{40}$", var.web_image_tag))
    error_message = "web_image_tag must look like staging-<40-hex-sha>."
  }
}

variable "app_url" {
  description = "Canonical origin of this environment. Must match the NEXT_PUBLIC_APP_URL the image was BUILT with - it is baked into the client bundle, so a mismatch produces links to the wrong host."
  type        = string
  default     = "https://app-staging.example.com"
}

# EVERY NAME HERE MUST ALREADY EXIST under acme/staging/*. ECS resolves the
# whole `secrets` block before it starts the container, so one missing name
# means the task never starts - "optional" is about the operator opting in, not
# about ECS tolerating a gap.
#
# The default is empty no longer, and the reason is a bug this caused: the
# secrets were uploaded to Secrets Manager and then nothing wired them, so
# `/api/demo` answered 500 with
#
#   Error: TURNSTILE_SECRET_KEY is not set in production
#
# while `describe-secret` happily confirmed the secret existed. Uploading is
# half the job; this list is the other half.
#
# Before ADDING a name, prove it resolves:
#   aws secretsmanager describe-secret --secret-id acme/staging/<NAME> \
#     --profile acme-staging-tf --region eu-central-1
#
# Before DESTROYING and recreating this environment, either upload these three
# first (scripts/aws/upload-app-secrets.mjs) or set this to [] for the first
# apply - otherwise every task fails to start and the failure looks like a
# networking problem rather than a missing secret.
variable "optional_secret_names" {
  description = "Third-party credentials to inject into the web service. Each name MUST already exist under acme/staging/*: ECS resolves every entry before the container starts, so a missing one stops the task from starting at all."
  type        = list(string)
  default = [
    "RESEND_API_KEY",
    "SENTRY_DSN",
    "TURNSTILE_SECRET_KEY",
  ]
}

variable "app_domain" {
  description = "Hostname the environment is reached under. Must be the host part of app_url."
  type        = string
  default     = "app-staging.example.com"
}

# The ONE declaration of the uploads prefix on the infrastructure side. Both
# modules take it as a required input (no module-level default), because the
# S3 key prefix, the bucket policy, the task role's PutObject resource and the
# CloudFront path pattern must be the same string or an upload writes somewhere
# the CDN does not serve.
#
# The fourth copy lives in the APP and is not a variable: PUBLIC_PREFIX in
# src/lib/storage/object-store.ts is a module-level `const 'uploads'`, used
# both as the S3 key prefix and as the relative URL written to the database.
# Changing this value therefore also needs a code change and a data migration
# for rows already written, which is exactly why it is worth having one place
# to change on this side.
variable "public_prefix" {
  description = "Key prefix in the uploads bucket, and the path CloudFront serves from it. MUST equal PUBLIC_PREFIX in src/lib/storage/object-store.ts (a hardcoded const, currently 'uploads'); changing it needs that code change plus a migration of already-stored /uploads/... URLs."
  type        = string
  default     = "uploads"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.public_prefix))
    error_message = "public_prefix must be a single lowercase path segment without slashes."
  }
}

# ONE flag for the whole client-IP question, and one flag on purpose.
#
# The app has two settings that describe the same fact - whether CloudFront is
# the only way in - and they must never be set independently:
#
#   TRUSTED_PROXY_HOPS               how many X-Forwarded-For entries to skip
#                                    from the END. 0 = bare ALB (it appends the
#                                    client itself), 1 = CloudFront in front.
#   TRUST_CLOUDFRONT_VIEWER_ADDRESS  read CloudFront's own, unforgeable
#                                    CloudFront-Viewer-Address header instead.
#
# hops=1 with the trust flag off is the combination that must never ship. At
# hops=1 the app reads XFF entry `length - 2`, and a chain of exactly two
# entries (`9.9.9.9, <alb-append>`) is indistinguishable from a legitimate one
# - so anyone hitting the ALB directly picks their own rate-limit key, per
# request. The trust flag is what removes the XFF chain from the answer
# entirely; the docblock on getClientIp in src/lib/request-context.ts spells
# the same trade out. Two variables would let a plan set one and not the other;
# one boolean cannot.
#
# The residual assumption this flag ASSERTS, and which the flip has to make
# true: a request can only reach the app through CloudFront. Terraform does not
# own the Express-managed ALB, so it cannot enforce that here - locking the
# ALB's security group to the com.amazonaws.global.cloudfront.origin-facing
# prefix list is the operator half of the same step. While the ALB stays
# directly reachable, a viewer who bypasses the CDN can send the header
# themselves.
#
# That last paragraph used to be advice. It is now a precondition: this flag
# cannot be set without `origin_locked_to_cloudfront`, which in turn cannot be
# set without a shared secret for CloudFront to send. A setting that is only
# safe while two other things are true has no business being independently
# settable, and the two validations below are what stop it from being one. The
# THIRD condition - that this module still writes and forwards the header at all
# - is asserted on `module.cdn.viewer_address_forwarded`, which fails the plan
# rather than the flag.
variable "cloudfront_in_front_of_alb" {
  description = "TRUE only once app_domain's DNS record points at the CloudFront distribution instead of the ALB. Sets TRUSTED_PROXY_HOPS and TRUST_CLOUDFRONT_VIEWER_ADDRESS together - they describe one fact and must never diverge. Refused unless origin_locked_to_cloudfront is also true, because at hops=1 an unlocked origin lets anyone who reaches the ALB directly write their own rate-limit key."
  type        = bool
  default     = false

  validation {
    condition     = !var.cloudfront_in_front_of_alb || var.origin_locked_to_cloudfront
    error_message = "cloudfront_in_front_of_alb requires origin_locked_to_cloudfront. Setting hops=1 and trusting CloudFront-Viewer-Address while the ALB is still reachable directly does not harden the client IP - it replaces a forgeable X-Forwarded-For head with a forgeable header and stops cross-checking the chain. Run `terraform output origin_lockdown_commands` first."
  }
}

# The operator's attestation that the ALB no longer answers anything that did
# not come through CloudFront. Terraform genuinely cannot check this: the load
# balancer, its security group and its one listener rule all belong to ECS
# Express Mode, and `aws_ecs_express_gateway_service` exports neither the
# balancer nor the group (modules/ecs-express-service/outputs.tf says so). So
# this is a human assertion made IN CODE, in the same commit as the flag it
# unlocks, reviewable and revertable - not a check.
#
# It is not free-standing either: CloudFront can only be distinguished from
# "some other AWS customer's distribution aimed at this ALB" by the shared
# secret, so this flag requires `origin_verify_secret` to be set. The prefix
# list alone admits every CloudFront origin-facing address there is.
#
# `terraform output origin_lockdown_commands` prints the two commands this
# attests to, in the order they must run.
variable "origin_locked_to_cloudfront" {
  description = "Set true ONLY after the ALB security group has been restricted to the com.amazonaws.global.cloudfront.origin-facing prefix list AND its listener rule requires the X-Origin-Verify header. Terraform cannot verify either - Express Mode owns the load balancer - so this is an attestation, and it is what unlocks cloudfront_in_front_of_alb."
  type        = bool
  default     = false

  validation {
    condition     = !var.origin_locked_to_cloudfront || var.origin_verify_secret != ""
    error_message = "origin_locked_to_cloudfront requires origin_verify_secret. Without it CloudFront sends no X-Origin-Verify header, so the listener rule cannot require one, and the prefix list on its own admits any CloudFront distribution in any AWS account."
  }
}

# The CloudFront side of the shared secret. Supply it out of band - a
# TF_VAR_origin_verify_secret in the shell that applies, or a tfvars file that
# is never committed - and put the SAME value in the ALB listener rule.
#
# Deliberately not read from Secrets Manager here. A data source would put the
# value in state exactly as this does (a custom origin header is part of the
# distribution config, which Terraform stores either way), while adding a
# plan-time dependency on a secret existing. The exposure is the same and the
# machinery is not.
variable "origin_verify_secret" {
  description = "Value CloudFront sends as X-Origin-Verify on every ALB origin request; empty (default) omits the header. Set it BEFORE the listener rule requires it - a rule demanding a header CloudFront is not sending 404s every request. Present in Terraform state and in the distribution config: a second factor behind the prefix list, not a credential."
  type        = string
  default     = ""
  sensitive   = true
}

# Inngest: the schedules for five migrated cron jobs, and the reason this is a
# flag rather than two more names in optional_secret_names.
#
# `optional_secret_names` is not "optional" in any ECS sense - ECS has no such
# concept. Every entry becomes a `secrets` item in the task definition, and the
# agent resolves ALL of them before the container starts; one that does not
# exist in Secrets Manager makes the task fail to start (ResourceInitialization
# error), not the app degrade. So the two Inngest keys cannot simply be added
# to the required list: acme/staging/INNGEST_EVENT_KEY and
# acme/staging/INNGEST_SIGNING_KEY do not exist yet, and whether they ever do
# is the operator's call.
#
# What is broken while this is false, stated plainly: with NODE_ENV=production
# and no INNGEST_DEV, the SDK stays in cloud mode and, with no signing key,
# every request to /api/inngest answers 500. Inngest therefore cannot register
# the app or invoke a function, so NOTHING in src/inngest/functions/index.ts -
# including the five schedules that moved off vercel.json in this phase - ever
# runs on ECS. Phase 5's fifth success criterion is unreachable until this is
# true.
# Both secrets exist as of 2026-08-28 (`aws secretsmanager describe-secret
# --secret-id acme/staging/INNGEST_EVENT_KEY` and ...SIGNING_KEY both resolve),
# and the applied service already carries them - the last apply was run with
# `-var inngest_secrets_uploaded=true` while the default here still said false.
# A default that disagrees with what is applied turns every plan into a
# non-empty one and makes the next apply STRIP the two secrets from the running
# task unless the operator remembers the flag. The default follows reality.
variable "inngest_secrets_uploaded" {
  description = "True once acme/staging/INNGEST_EVENT_KEY and acme/staging/INNGEST_SIGNING_KEY both exist (scripts/aws/upload-app-secrets.mjs writes them). Adds them to the task definition; a name listed there without a secret behind it makes the ECS task fail to start rather than start degraded. Set back to false only if the secrets are deleted."
  type        = bool
  default     = true
}

variable "cloudfront_aliases" {
  description = "Alternate domain names for the distribution. EMPTY on purpose: stage 1 keeps app_domain pointing at the ALB, so the CDN can be exercised at its *.cloudfront.net name without any user path depending on it."
  type        = list(string)
  default     = []
}

variable "cloudfront_certificate_arn" {
  description = "ACM certificate for cloudfront_aliases, issued IN us-east-1 (CloudFront reads certificates from that Region only). Empty in stage 1. Requesting it needs a us-east-1 provider alias, which is deliberately not declared while it would have nothing to do - see modules/cloudfront/variables.tf for the three-step switch."
  type        = string
  default     = ""
}

# --- Phase 6: scheduled jobs -------------------------------------------------

variable "ops_alert_email" {
  description = "Address subscribed to the ops SNS topic the cron alarms publish to. Empty leaves the topic without a subscriber: the alarms still change state and are visible in the console, but nobody is told. AWS sends a confirmation mail that has to be clicked before the subscription is live."
  type        = string
  default     = ""
}

# The schedule surface. It is written here rather than derived, because it is
# the single place that says what production is supposed to run and when.
#
# Six schedules, not twenty-one. `run-daily` is a dispatcher: it fans out to
# sixteen sub-jobs inside one request and reports a per-job summary
# (src/app/api/cron/run-daily/route.ts), which is one Fargate launch instead of
# sixteen and keeps the telemetry pair in its required order - the raw purge
# must not run before the rollup that reads those rows.
#
# Expressions are EventBridge Scheduler's SIX-field cron, and the Unix original
# each one was converted from is carried next to it. The two syntaxes differ in
# ways that fail silently: Scheduler adds a year field, requires `?` in exactly
# one of day-of-month / day-of-week, and numbers weekdays with Sunday = 1, so a
# literal Unix `0 0 * * 1` would land on Sunday.
variable "cron_schedules" {
  description = "EventBridge schedules for the application's cron routes, keyed by job slug. The key becomes the path segment in /api/cron/<key> and the command override."
  type = map(object({
    expression      = string
    unix_equivalent = string
    description     = string
  }))

  default = {
    run-daily = {
      expression      = "cron(0 3 * * ? *)"
      unix_equivalent = "0 3 * * *"
      description     = "Daily dispatcher: sixteen jobs in one request, telemetry rollup before purge."
    }
    run-weekly = {
      expression      = "cron(0 0 ? * MON *)"
      unix_equivalent = "0 0 * * 1"
      description     = "Weekly XP reset, weekly challenges, and the monthly/season resets when the 1st is a Monday."
    }
    auto-scoring-requests = {
      expression      = "cron(0 4 * * ? *)"
      unix_equivalent = "0 4 * * *"
      description     = "Fans attribute-scoring requests out per athlete."
    }
    cleanup-ai-cache = {
      expression      = "cron(0 5 * * ? *)"
      unix_equivalent = "0 5 * * *"
      description     = "Drops expired Claude response cache rows."
    }
    db-role-check = {
      expression      = "cron(0 6 * * ? *)"
      unix_equivalent = "0 6 * * *"
      description     = "Verifies the app still connects as acme_app, i.e. that RLS is actually in force."
    }
    enrich-sentry-linear = {
      expression      = "cron(0 7 * * ? *)"
      unix_equivalent = "0 7 * * *"
      description     = "Enriches Sentry issues with Linear context."
    }
  }
}
