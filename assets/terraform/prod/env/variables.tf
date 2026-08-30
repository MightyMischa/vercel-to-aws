# --- The artefact ------------------------------------------------------------
#
# All three image tags are REQUIRED, with no default. That is the first real
# divergence from staging/env, and it is deliberate.
#
# Staging defaults each tag to a concrete `staging-<sha>` because staging is
# where the pipeline was built incrementally: there were applies to run before
# an image existed, and a default that rots in git is an acceptable price for
# being able to plan the network layer on day one.
#
# Prod has the opposite requirement. Staging exists precisely so that production
# never has to be stood up incrementally, so the env layer here is applied
# against an artefact that has already run somewhere else. A default would be a
# tag nobody chose, and "which commit is production on" would be answerable only
# by reading state. Naming it on every apply is the point.
#
# Consequence to know before the first apply: `terraform plan` in this root is
# impossible until all three images exist in ECR. Publish them first - see
# ../README.md, "Before env can be applied".

variable "web_image_tag" {
  description = "Tag of the runtime image the web service runs (prod-<sha>). Bumping it IS the deploy; the commit behind it is the audit trail."
  type        = string

  validation {
    condition     = can(regex("^prod-[0-9a-f]{40}$", var.web_image_tag))
    error_message = "web_image_tag must look like prod-<40-hex-sha>. ECR lifecycle rules match on the tag prefix, so a tag that does not start with prod- also falls outside the retention rule meant to keep it."
  }
}

variable "migrate_image_tag" {
  description = "Tag of the migrate image (prod-<sha>-migrate) for the FIRST task-definition revision. Later revisions are registered by the RunTask workflow."
  type        = string

  validation {
    condition     = can(regex("^prod-[0-9a-f]{40}-migrate$", var.migrate_image_tag))
    error_message = "migrate_image_tag must look like prod-<40-hex-sha>-migrate."
  }
}

variable "dbtools_image_tag" {
  description = "Tag of the dbtools image (prod-<sha>-dbtools) for the FIRST revision of the gate/probe task. Later revisions are registered by whoever runs the gates."
  type        = string

  validation {
    condition     = can(regex("^prod-[0-9a-f]{40}-dbtools$", var.dbtools_image_tag))
    error_message = "dbtools_image_tag must look like prod-<40-hex-sha>-dbtools."
  }
}

# --- Identity ----------------------------------------------------------------

variable "app_url" {
  description = "Canonical origin of this environment. Must match the NEXT_PUBLIC_APP_URL the image was BUILT with - it is baked into the client bundle, so a mismatch produces links to the wrong host."
  type        = string
  default     = "https://app.example.com"
}

variable "app_domain" {
  description = "Hostname the environment is reached under. Must be the host part of app_url."
  type        = string
  default     = "app.example.com"
}

# The ONE declaration of the uploads prefix on the infrastructure side. Both
# modules take it as a required input (no module-level default), because the
# S3 key prefix, the bucket policy, the task role's PutObject resource and the
# CloudFront path pattern must be the same string or an upload writes somewhere
# the CDN does not serve.
#
# The fourth copy lives in the APP and is not a variable: PUBLIC_PREFIX in
# src/lib/storage/object-store.ts is a module-level `const 'uploads'`, used both
# as the S3 key prefix and as the relative URL written to the database.
variable "public_prefix" {
  description = "Key prefix in the uploads bucket, and the path CloudFront serves from it. MUST equal PUBLIC_PREFIX in src/lib/storage/object-store.ts (a hardcoded const, currently 'uploads')."
  type        = string
  default     = "uploads"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.public_prefix))
    error_message = "public_prefix must be a single lowercase path segment without slashes."
  }
}

# --- Database ----------------------------------------------------------------

# Multi-AZ is deferred to AFTER go-live (assessment 7.2: PITR covers data loss
# until there are paying customers behind it, and Multi-AZ doubles the compute
# line). It is a FLAG rather than a rebuild on purpose, and that is a property
# of the resource rather than a hope: `multi_az` is a modifiable attribute of
# aws_db_instance, so RDS converts the Single-AZ instance in place by building a
# standby and syncing it. The instance keeps its endpoint, its identifier and
# its data; there is a failover-length blip when the conversion completes, and
# no replacement.
#
# Flip it together with db_apply_immediately, or the conversion waits for the
# Sunday maintenance window and "prod is Multi-AZ now" stays untrue for up to a
# week with nothing saying so.
variable "db_multi_az" {
  description = "Single-AZ to start (assessment 7.2). Flipping to true is an in-place RDS modification, not a replacement."
  type        = bool
  default     = false
}

# false, where staging is true. On staging an immediate modification is a
# convenience; here it is a decision to take a maintenance action during
# business hours. The default therefore defers to the Sunday 03:00-04:00 UTC
# window, and anything that genuinely must not wait is applied with an explicit
# -var db_apply_immediately=true, so the choice appears in the command that made
# it rather than in a default nobody re-reads.
variable "db_apply_immediately" {
  description = "Apply RDS modifications outside the maintenance window. Pass true deliberately, per change; the default defers to the window."
  type        = bool
  default     = false
}

# --- Service sizing ----------------------------------------------------------

# Two tasks, from assessment 9.2's production line (2 x 0.5 vCPU / 1 GB). 9.3
# lists "1 task with autoscaling 1->2" as a LEAN-start lever, i.e. explicitly a
# reduction from this baseline rather than the baseline itself.
#
# One task in production would make every task replacement - a deploy, a
# hardware event, an OOM - total downtime, and there is no environment behind
# prod to absorb that. Two is the smallest number that is not a single point of
# failure.
#
# This defaulted to 1 while the precondition for 2 was unmeasured. It is
# measured now. Above one task, what keeps the login and 2FA caps from
# multiplying by the task count is the rate limiter's SHARED counter, which runs
# through a STANDALONE ioredis client against an endpoint AWS documents as
# cluster-mode enabled (src/lib/rate-limit-store-valkey.ts). On staging,
# 2026-08-28, with both tasks serving:
#
#   - 40 calls to /api/health returned exactly two distinct taskId values, 20
#     and 20, with an identical `version` - so both talk to one cache under one
#     namespace;
#   - /api/auth/login answered 401 on attempts 1 to 5 and 429 from attempt 6,
#     i.e. `limit`, not `limit x tasks`;
#   - /api/health reports rateLimitStore "ok", which is a capability probe - the
#     limiter's real Lua EVAL against a throwaway key, not a PING - so an
#     endpoint that answers PING and refuses EVAL fails it.
#
# Prod's cache is the same service, the same module and the same client, so the
# mechanism is not in question here. What is still per-environment is whether
# THIS cache is reachable and answering EVAL, and that is a post-apply check
# rather than a reason to start at 1: confirm `rateLimitStore: "ok"` on this
# environment's own /api/health before it carries traffic.
# `terraform output two_task_preconditions` prints the check.
variable "task_count" {
  description = "Web tasks, both minimum and maximum (the module pins min = max, so nothing scales). 2 is the assessment 9.2 production baseline; the shared rate-limit counter it depends on was measured on staging on 2026-08-28. Confirm rateLimitStore \"ok\" on this environment's /api/health before it carries traffic."
  type        = number
  default     = 2

  validation {
    condition     = var.task_count >= 1
    error_message = "task_count must be at least 1."
  }
}

# Enabled, where staging disables it. Roughly 3 $/month per cluster plus the
# per-metric charge, against being unable to answer "was it CPU, memory or the
# task count" during the first production incident. A staging incident can be
# reproduced; a production one cannot.
variable "container_insights" {
  description = "ECS Container Insights on the cluster. 'enabled' is the classic tier; 'enhanced' adds per-container metrics at a higher price."
  type        = string
  default     = "enabled"

  validation {
    condition     = contains(["enabled", "enhanced", "disabled"], var.container_insights)
    error_message = "container_insights must be enabled, enhanced or disabled."
  }
}

# --- Secrets -----------------------------------------------------------------

# Empty, and it stays empty until each name has a secret behind it.
#
# `optional` describes the OPERATOR's choice, never an ECS capability: the agent
# resolves every entry in a container's `secrets` list BEFORE the container
# starts, so a name without a secret makes the task fail to start
# (ResourceInitializationError) rather than start with the variable unset.
#
# For prod that has a sharper edge than for staging, because several of these
# are not optional to the PRODUCT: without STRIPE_SECRET_KEY billing is dead,
# without RESEND_API_KEY no invitation or verification mail is sent, and without
# TURNSTILE_SECRET_KEY admin login refuses everyone (the dev auto-skip is gated
# on the keys being absent, which stops being an acceptable state the moment
# real admins log in).
#
# So the list is empty here and the go-live set is printed by
# `terraform output secrets_before_go_live`, which also names what breaks per
# missing secret. Add each name in the same change that uploads it.
variable "optional_secret_names" {
  description = "Third-party credentials to inject into the web service, once each exists under acme/prod/*. A name listed here without a secret behind it makes the ECS task fail to start."
  type        = list(string)

  # Filled on 2026-08-29, in the same change that uploaded them, which is the
  # rule this variable was written with. Each was verified against its own
  # issuer first (scripts/aws/verify-provider-keys.mjs) - two of the values
  # carried over from the local .env turned out to be revoked, and uploading
  # them would have produced an environment where mail and AI answer 401 with
  # /api/health staying green.
  #
  # Deliberately ABSENT:
  #   ANTHROPIC_API_KEY   - not uploaded; the value to hand was truncated. Every
  #                         AI route throws on first use until it is. Listing it
  #                         here before it exists would stop the task starting.
  #   STRIPE_*            - billing is not live in production.
  #   INNGEST_*           - they ride var.inngest_secrets_uploaded instead, and
  #                         that stays false: the reminder pipeline is
  #                         event-driven and waits for phase 7.
  default = [
    "RESEND_API_KEY",
    "TURNSTILE_SECRET_KEY",
    "VAPID_PRIVATE_KEY",
    "VAPID_SUBJECT",
    "SENTRY_DSN",
  ]
}

# The Inngest pair rides its own flag rather than the list above, because the
# difference is "no scheduled job runs" versus "the task does not start".
# With NODE_ENV=production and no INNGEST_DEV the SDK stays in cloud mode, and
# with no signing key every request to /api/inngest answers 500 - so Inngest can
# neither register the app nor invoke a function, and nothing in
# src/inngest/functions/index.ts ever runs.
variable "inngest_secrets_uploaded" {
  description = "Flip to true ONLY after acme/prod/INNGEST_EVENT_KEY and acme/prod/INNGEST_SIGNING_KEY both exist. While false, /api/inngest answers 500 and no scheduled job runs."
  type        = bool
  default     = false
}

# --- Custom domain: OFF, and off is the point --------------------------------
#
# The single switch for everything to do with app.example.com. While it is false
# the distribution answers only at its own *.cloudfront.net name, which is
# enough to exercise and verify the whole environment end to end without any
# user path depending on it.
#
# It is off by DEFAULT because it is also off by NECESSITY today. app.example.com
# is currently a CNAME to Vercel, and the name it points at publishes four CAA
# records with `0 issue` tags naming sectigo, letsencrypt, globalsign and
# pki.goog. A CAA lookup chases aliases (RFC 8659 section 3) and an `issue` tag
# restricts ordinary non-wildcard issuance (section 4.2), so ACM - authorized
# only by amazon.com / amazontrust.com / awstrust.com / amazonaws.com - is
# FORBIDDEN from issuing for this name and answers CAA_ERROR. It looks exactly
# like a wrong DNS entry and is not one
# (docs/operations/aws-staging-db-runbook.md, "Why the domain is not
# staging.app.example.com").
#
# There is therefore no certificate to point this at yet, and the ordering is
# the whole difficulty: the CAA obstruction lifts only when app.example.com stops
# resolving to Vercel, and CloudFront cannot serve the alias before the
# certificate exists. ../README.md, "The app.example.com cutover", carries the
# sequence and the two ways out of it.
#
# Why there is no us-east-1 provider alias anywhere in this configuration: a
# provider block cannot be made conditional, so declaring one would mean every
# plan of every unrelated change configures a second AWS provider for a
# certificate that cannot be issued. The certificate is requested out of band
# (one CLI command, in ../README.md) and its ARN comes in through the variable
# below, which modules/cloudfront already validates as being in us-east-1.
variable "custom_domain_enabled" {
  description = "Serve app_domain from the CloudFront distribution. Requires an ACM certificate in us-east-1 covering it, which cannot be issued while app.example.com is a CNAME to Vercel."
  type        = bool
  default     = false

  validation {
    condition     = !var.custom_domain_enabled || var.cloudfront_certificate_arn != ""
    error_message = "custom_domain_enabled requires cloudfront_certificate_arn. CloudFront cannot serve an alternate domain name with the *.cloudfront.net certificate, and it says so only at apply."
  }
}

variable "cloudfront_certificate_arn" {
  description = "ACM certificate for app_domain, issued IN us-east-1 (CloudFront reads certificates from that Region only, wherever the origin lives). Empty until the CAA obstruction on app.example.com is cleared."
  type        = string
  default     = ""

  validation {
    condition     = var.cloudfront_certificate_arn == "" || can(regex("^arn:aws:acm:us-east-1:", var.cloudfront_certificate_arn))
    error_message = "CloudFront reads certificates from us-east-1 only; an eu-central-1 ARN is rejected at apply with a much less obvious error."
  }
}

# --- The client-IP interlock -------------------------------------------------
#
# Carried over from staging/env unchanged in substance, because it is a security
# control and not boilerplate. One flag for the whole client-IP question, on
# purpose: the app has two settings that describe the same fact - whether
# CloudFront is the only way in - and they must never be set independently.
#
#   TRUSTED_PROXY_HOPS               how many X-Forwarded-For entries to skip
#                                    from the END. 0 = bare ALB (it appends the
#                                    client itself), 1 = CloudFront in front.
#   TRUST_CLOUDFRONT_VIEWER_ADDRESS  read CloudFront's own, unforgeable
#                                    CloudFront-Viewer-Address header instead.
#
# hops=1 with the trust flag off is the combination that must never ship. At
# hops=1 the app reads XFF entry `length - 2`, and a chain of exactly two
# entries (`9.9.9.9, <alb-append>`) is indistinguishable from a legitimate one -
# so anyone hitting the ALB directly picks their own rate-limit key, per
# request. The trust flag is what removes the XFF chain from the answer
# entirely; the docblock on getClientIp in src/lib/request-context.ts spells the
# same trade out.
#
# Prod adds ONE precondition staging does not have: custom_domain_enabled. On
# staging the DNS switch moved a name that already resolved to the ALB; here
# app_domain can only resolve to the distribution once the distribution actually
# serves that alias, and pointing DNS at a CloudFront distribution that does not
# claim the name yields 403 from the edge for every request, before any origin
# is contacted.
variable "cloudfront_in_front_of_alb" {
  description = "TRUE only once app_domain's DNS record points at the CloudFront distribution. Sets TRUSTED_PROXY_HOPS and TRUST_CLOUDFRONT_VIEWER_ADDRESS together - they describe one fact and must never diverge."
  type        = bool
  default     = false

  validation {
    condition     = !var.cloudfront_in_front_of_alb || var.origin_locked_to_cloudfront
    error_message = "cloudfront_in_front_of_alb requires origin_locked_to_cloudfront. Setting hops=1 and trusting CloudFront-Viewer-Address while the ALB is still reachable directly does not harden the client IP - it replaces a forgeable X-Forwarded-For head with a forgeable header and stops cross-checking the chain. Run `terraform output origin_lockdown_commands` first."
  }

  validation {
    condition     = !var.cloudfront_in_front_of_alb || var.custom_domain_enabled
    error_message = "cloudfront_in_front_of_alb requires custom_domain_enabled. Without the alias the distribution does not claim app_domain, so a DNS record pointing at it is answered with 403 by CloudFront before any origin is contacted."
  }
}

# The operator's attestation that the ALB no longer answers anything that did
# not come through CloudFront. Terraform genuinely cannot check this: the load
# balancer, its security group and its one listener rule all belong to ECS
# Express Mode, and `aws_ecs_express_gateway_service` exports neither the
# balancer nor the group. So this is a human assertion made IN CODE, in the same
# commit as the flag it unlocks, reviewable and revertable - not a check.
#
# It is not free-standing either: CloudFront can only be distinguished from
# "some other AWS customer's distribution aimed at this ALB" by the shared
# secret, so this flag requires origin_verify_secret. The prefix list alone
# admits every CloudFront origin-facing address there is.
variable "origin_locked_to_cloudfront" {
  description = "Set true ONLY after the ALB security group has been restricted to the com.amazonaws.global.cloudfront.origin-facing prefix list AND its listener rule requires the X-Origin-Verify header. Terraform cannot verify either, so this is an attestation."
  type        = bool
  default     = false

  validation {
    condition     = !var.origin_locked_to_cloudfront || var.origin_verify_secret != ""
    error_message = "origin_locked_to_cloudfront requires origin_verify_secret. Without it CloudFront sends no X-Origin-Verify header, so the listener rule cannot require one, and the prefix list on its own admits any CloudFront distribution in any AWS account."
  }
}

# Supply it out of band - a TF_VAR_origin_verify_secret in the shell that
# applies, or a tfvars file that is never committed - and put the SAME value in
# the ALB listener rule.
#
# Deliberately not read from Secrets Manager. A data source would put the value
# in state exactly as this does (a custom origin header is part of the
# distribution config, which Terraform stores either way) while adding a
# plan-time dependency on a secret existing. The exposure is the same and the
# machinery is not.
variable "origin_verify_secret" {
  description = "Value CloudFront sends as X-Origin-Verify on every ALB origin request; empty (default) omits the header. Set it BEFORE the listener rule requires it - a rule demanding a header CloudFront is not sending 404s every request. A second factor behind the prefix list, not a credential."
  type        = string
  default     = ""
  sensitive   = true
}


variable "ops_alert_email" {
  description = "Address subscribed to the ops SNS topic the cron alarms publish to. Empty leaves the topic without a subscriber: the alarms still change state and are visible in the console, but nobody is told. AWS sends a confirmation mail that has to be clicked before the subscription is live."
  type        = string
  default     = ""
}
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

variable "state_bucket" {
  description = "Terraform state bucket, reused for the one-off cutover dump under restore/. Private and KMS-encrypted, unlike the uploads bucket, which sits behind a CDN."
  type        = string
  default     = "acme-tfstate-111111111111-eu-central-1"
}
