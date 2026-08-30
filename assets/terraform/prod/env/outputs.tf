output "account_id" {
  value = data.aws_caller_identity.current.account_id
}

output "vpc_id" {
  value = module.network.vpc_id
}

output "public_subnet_ids" {
  description = "For the migrate/dbtools RunTask and the Express service network_configuration."
  value       = module.network.public_subnet_ids
}

output "app_security_group_id" {
  description = "For the migrate/dbtools RunTask and the Express service network_configuration."
  value       = module.network.app_security_group_id
}

output "db_address" {
  value = module.db.address
}

output "db_master_user_secret_arn" {
  description = "RDS-managed {username,password} secret, read by the migrate task and rotated by RDS."
  value       = module.db.master_user_secret_arn
}

# The settings that make this database not-staging, in one place, because
# they are the ones a reader most wants to confirm and the ones a careless
# variable override most easily undoes.
output "db_durability" {
  description = "The production durability posture, printed so it can be checked without reading state."
  value = {
    deletion_protection         = true
    final_snapshot              = "acme-${local.environment}-final (skip_final_snapshot = false)"
    pitr_retention_days         = 35
    org_backup_vault            = "tag Backup=daily is set; the organisation backup policy takes 35-day vault copies into the Log Archive account"
    multi_az                    = var.db_multi_az
    multi_az_is_a_flag          = "aws_db_instance.multi_az is modifiable: RDS builds and syncs a standby in place, keeping the endpoint, the identifier and the data. Promote it with -var db_multi_az=true -var db_apply_immediately=true, or the conversion waits for Sun 03:00-04:00 UTC"
    modifications_wait_for      = var.db_apply_immediately ? "nothing - apply_immediately is true for this apply" : "Sun 03:00-04:00 UTC (maintenance window)"
    why_not_multi_az_at_go_live = "assessment 7.2 - PITR covers data loss, and Multi-AZ doubles the compute line before there are paying customers behind it"
  }
}

output "ecs_cluster_name" {
  value = aws_ecs_cluster.this.name
}

output "migrate_task_definition_family" {
  value = aws_ecs_task_definition.migrate.family
}

output "dbtools_task_definition_family" {
  description = "Runs the repository's database gates, the cross-tenant probe and scripts/aws/bootstrap-app-role.mjs, by overriding the command."
  value       = aws_ecs_task_definition.dbtools.family
}

output "migrate_log_group" {
  value = aws_cloudwatch_log_group.migrate.name
}

# Ready-to-run command for the operator (the RunTask workflow does the same).
output "migrate_run_task_command" {
  value = join(" ", [
    "aws ecs run-task --profile acme-prod-tf --region eu-central-1",
    "--cluster ${aws_ecs_cluster.this.name}",
    "--task-definition ${aws_ecs_task_definition.migrate.family}",
    "--launch-type FARGATE",
    "--network-configuration 'awsvpcConfiguration={subnets=[${join(",", module.network.public_subnet_ids)}],securityGroups=[${module.network.app_security_group_id}],assignPublicIp=ENABLED}'",
  ])
}

output "web_endpoints" {
  description = "URLs Express Mode created for the web service. Until custom_domain_enabled these, and the CloudFront name below, are the only ways in."
  value       = module.web.endpoints
}

output "web_log_group" {
  value = module.web.log_group
}

output "cloudfront_domain_name" {
  description = "The distribution's own name. While custom_domain_enabled is false this is the ONLY way to reach it - app.example.com is still served by Vercel."
  value       = module.cdn.domain_name
}

output "cloudfront_distribution_id" {
  description = "For `aws cloudfront create-invalidation` when a cached /uploads/* object has to be dropped early."
  value       = module.cdn.distribution_id
}

output "uploads_bucket_name" {
  description = "The app's UPLOADS_BUCKET."
  value       = module.uploads.bucket_name
}

output "ecs_task_role_arn" {
  description = "Identity of the application process (distinct from the task EXECUTION role in the platform layer)."
  value       = module.uploads.task_role_arn
}

output "valkey_url" {
  description = "The app's VALKEY_URL. rediss://, because ElastiCache Serverless has no plaintext port."
  value       = module.valkey.url
}

# --- Secrets that must exist before this environment can carry users ---------
#
# Two lists, because they fail differently and the difference decides the order
# they are dealt with in.
#
# `required` is already in the task definition (modules/ecs-express-service
# hardcodes twelve names plus DATABASE_APP_PASSWORD). Six of the twelve are
# validated at boot and throw - JWT_SECRET, TOTP_TEMP_SECRET,
# TRUSTED_DEVICE_SECRET (src/lib/auth.ts) and ADMIN_JWT_SECRET,
# ADMIN_TOTP_TEMP_SECRET, IMPERSONATION_SECRET (src/lib/admin-auth.ts), both via
# src/instrumentation.ts. The other six are lazy-validated at first use and
# would not stop a boot. All thirteen must still EXIST before the first apply,
# for a different reason: ECS resolves the whole `secrets` list before the
# container starts. Every one of them must exist under acme/prod/*
# BEFORE the first apply of this root: the ECS agent resolves every entry before
# the container starts, so a missing one is a task that never starts, reported
# as ResourceInitializationError rather than as a missing configuration value.
# scripts/aws/create-app-secrets.mjs prod creates all thirteen in one run.
#
# `before_go_live` is NOT in the task definition yet. Each name has to be
# uploaded first (scripts/aws/upload-app-secrets.mjs prod) and then ADDED to
# var.optional_secret_names in the same change - adding the name first is what
# turns a degraded feature into a service that will not start.
output "secrets_before_go_live" {
  description = "What has to exist in Secrets Manager under acme/prod/*, in which order, and what breaks per missing name."
  value = {
    required_before_first_apply = {
      names = [
        "JWT_SECRET", "ADMIN_JWT_SECRET", "TOTP_TEMP_SECRET", "ADMIN_TOTP_TEMP_SECRET",
        "TRUSTED_DEVICE_SECRET", "IMPERSONATION_SECRET", "TOTP_ENCRYPTION_KEY",
        "CALENDAR_TOKEN_KEY", "INTERNAL_API_SECRET", "CRON_SECRET",
        "TELEMETRY_HMAC_SECRET", "MARKETING_INBOUND_SECRET", "DATABASE_APP_PASSWORD",
      ]
      create_with = "AWS_PROFILE=acme-prod-tf node scripts/aws/create-app-secrets.mjs prod"
      failure     = "the web task does not start (ResourceInitializationError); the service never becomes healthy"
      note        = "these are pure randomness with no issuer, so they are GENERATED for prod and are never staging's values"
    }

    before_go_live = {
      "STRIPE_SECRET_KEY"     = "billing is dead: no checkout, no subscription sync, no webhook signature check"
      "STRIPE_WEBHOOK_SECRET" = "Stripe events are rejected, so stage transitions and subscription state stop tracking reality"
      "RESEND_API_KEY"        = "no transactional mail at all - invitations, verification, password reset. EMAIL_PROVIDER is derived from this list, so without the key the transport stays \"console\" and every mail becomes a log line rather than an error"
      "ANTHROPIC_API_KEY"     = "every AI analysis route fails"
      "TURNSTILE_SECRET_KEY"  = "verifyTurnstile THROWS in production, so register, forgot-password, admin login and demo all fail on submit while /api/health stays green; the dev auto-skip is not a production state"
      "VAPID_PRIVATE_KEY"     = "web push delivery fails silently for every subscriber"
      "VAPID_SUBJECT"         = "OPTIONAL - src/lib/push-notifications.ts defaults it to mailto:push@example.com. The value that actually gates push is the BUILD ARG NEXT_PUBLIC_VAPID_PUBLIC_KEY, read at module load; without it push is off whatever this secret says"
      "SENTRY_DSN"            = "no error reporting: the first production incident is invisible"
      "INNGEST_EVENT_KEY"     = "see inngest_wiring below - handled by its own flag, not by this list"
      "INNGEST_SIGNING_KEY"   = "see inngest_wiring below - handled by its own flag, not by this list"
    }

    upload_with = "AWS_PROFILE=acme-prod-tf node scripts/aws/upload-app-secrets.mjs prod <file>   # then delete the file"

    order = [
      "1. upload the secret",
      "2. `aws secretsmanager describe-secret --secret-id acme/prod/<NAME> --profile acme-prod-tf --region eu-central-1` must resolve",
      "3. add the name to optional_secret_names and apply - never before step 2",
    ]
  }
}

# --- What two tasks assume, and how to prove it ------------------------------
#
# task_count is 2 (variables.tf). Two tasks are only correct while the rate
# limiter and the ISR cache are genuinely shared, and BOTH degrade quietly if
# they are not: the Valkey store falls back to an in-memory store and the cache
# handler falls back to per-task storage. Neither logs an error a dashboard
# would catch, and the visible symptom of the first one is "the rate limit is
# twice as generous as configured", which nobody notices until it matters.
#
# Terraform cannot check either. It configures them and prints this.
output "two_task_preconditions" {
  description = "The checks that have to be green before this environment carries traffic at task_count > 1. Nothing here is verified by terraform apply."
  value = {
    task_count = var.task_count

    why = "at N tasks an unshared limiter multiplies every cap by N; for adminLoginRateLimiter that is a brute-force weakening, and src/lib/rate-limit-store-valkey.ts degrades to in-memory rather than failing"

    checks = [
      "1. Same build on both tasks: `curl -sS https://${module.cdn.domain_name}/api/health` a few times and confirm two distinct X-Acme-Task values reporting the SAME `version`. Different versions mean a deploy is mid-flight, and the two are on different cache namespaces by design",
      "2. Rate limit is shared: drive an endpoint past its cap and confirm the first 429 arrives at the configured limit, not at limit x ${var.task_count}. This is the check that fails if the Valkey connection degraded",
      "3. Valkey is actually reached: `aws elasticache describe-serverless-caches --region eu-central-1 --profile acme-prod-tf` for the cache, then confirm non-zero ElastiCacheProcessingUnits in CloudWatch during step 2. Zero ECPU with traffic running means every task is on its own in-memory store",
      "4. The staging gate for the same question is docs/operations/aws-staging-db-runbook.md, \"Valkey - the gate\". Run it THERE first: ElastiCache Serverless is cluster-mode enabled and the store connects with ioredis' standalone constructor, and prod is not the place to discover that assumption is wrong",
    ]

    if_it_fails = "set -var task_count=1 and re-apply. One task is correct-but-fragile; two tasks with an unshared limiter is fragile-and-wrong, and only one of those is a safe place to spend a night"
  }
}

# --- Custom domain ------------------------------------------------------------
#
# The state of the one thing that cannot be finished from this repository.
output "custom_domain_status" {
  description = "Whether app.example.com is served from this environment, and the blocker if it is not."
  value = {
    enabled       = var.custom_domain_enabled
    app_domain    = var.app_domain
    served_now_at = var.custom_domain_enabled ? "https://${var.app_domain} (CloudFront alias)" : "https://${module.cdn.domain_name} only - ${var.app_domain} still resolves to Vercel"

    blocker = var.custom_domain_enabled ? "none" : join(" ", [
      "ACM cannot issue for ${var.app_domain} while it is a CNAME to Vercel.",
      "A CAA lookup chases aliases (RFC 8659 section 3) and the Vercel target publishes four `0 issue` records naming sectigo, letsencrypt, globalsign and pki.goog;",
      "an `issue` tag restricts ordinary non-wildcard issuance (section 4.2) and ACM is authorized only by amazon.com, amazontrust.com, awstrust.com or amazonaws.com.",
      "The request fails with CAA_ERROR, which looks exactly like a wrong DNS entry and is not one.",
    ])

    # Deliberately a description rather than a command chain: the two ways out
    # differ in cost and in who has to be awake, and picking between them is not
    # a thing to do from an output. ../README.md has the full sequence.
    ways_out = var.custom_domain_enabled ? [] : [
      "A. Move the example.com zone to Route 53 and make app.example.com an ALIAS A record to the distribution. CAA then resolves against example.com, which publishes none, and ACM issues normally. This is the only option with no user-visible gap, because the record can be created and cut over after the certificate exists",
      "B. Keep the zone at All-Inkl and accept a gap: delete the Vercel CNAME, point app.example.com at the distribution (CAA then chases to *.cloudfront.net, which authorizes amazon.com), request and validate the certificate, then apply with -var custom_domain_enabled=true. Between the DNS change and the apply, CloudFront answers 403 for the alias it does not yet serve",
      "C. Do neither and run production on a sibling name, as staging does with app-staging.example.com. It works, and it is the option that quietly becomes permanent",
    ]

    certificate = {
      arn       = var.cloudfront_certificate_arn
      region    = "us-east-1 - CloudFront reads certificates from that Region only, wherever the origin lives"
      owned_by  = "NOT this configuration. A provider alias cannot be made conditional, so declaring a us-east-1 provider for a certificate that cannot yet be issued would configure a second provider on every plan of every unrelated change"
      create_it = "aws acm request-certificate --region us-east-1 --profile acme-prod-tf --domain-name ${var.app_domain} --validation-method DNS --query CertificateArn --output text"
      then      = "aws acm describe-certificate --region us-east-1 --profile acme-prod-tf --certificate-arn <arn> --query 'Certificate.DomainValidationOptions[0].ResourceRecord'   # enter that CNAME at the DNS host, then pass the ARN as cloudfront_certificate_arn"
    }
  }
}

# ONE record, where staging's equivalent prints two. Prod has no ALB
# certificate: CloudFront reaches the load balancer at the balancer's own name,
# so app.example.com only ever has to be valid at the edge. See the "No ALB
# certificate" comment in main.tf.
output "dns_records_to_create" {
  description = "What to enter at the DNS host. The ACM validation record is not here because this configuration does not own the certificate - custom_domain_status.certificate prints how to read it."
  value = var.custom_domain_enabled ? {
    service = {
      type  = "CNAME"
      name  = "${var.app_domain}."
      value = "${module.cdn.domain_name}."
      note  = "points the name at the DISTRIBUTION, not at the load balancer. The ALB is reached only by CloudFront, at its own ka-....on.aws name"
    }
    } : {
    service = {
      type  = "none yet"
      name  = var.app_domain
      value = "unchanged - still Vercel"
      note  = "custom_domain_enabled is false. See custom_domain_status for why, and for the two ways out"
    }
  }
}

# Stage-1 asymmetry, printed rather than left to be discovered: the app WRITES
# to S3 and stores a relative /<public_prefix>/<key> URL, but while
# custom_domain_enabled is false the only host that serves that path from the
# bucket is the distribution's own name.
output "uploads_read_path" {
  description = "How to retrieve an upload before the custom domain is live, and why it is not yet the hostname users are on."
  value = {
    writes_to        = module.uploads.bucket_name
    stored_url_shape = "/${var.public_prefix}/<key>  (relative - no rewrite needed at the DNS switch)"
    retrievable_at   = "https://${module.cdn.domain_name}/${var.public_prefix}/<key>"
    resolved_by      = "custom_domain_enabled = true, once the certificate exists"

    image_baked_legacy_files = "handled by aws_s3_object.legacy_uploads - ${length(local.legacy_upload_files)} object(s) copied from public/${var.public_prefix}/ at apply time"

    # `test -n "$KEY"` is load-bearing, not a nicety: with nothing uploaded yet
    # the listing is empty and the curl below would request the distribution
    # ROOT, which the DEFAULT behaviour serves from the app - a 200 text/html
    # that reads like a pass while proving nothing about S3.
    prove_it = join(" && ", [
      "KEY=$(aws s3 ls s3://${module.uploads.bucket_name}/${var.public_prefix}/ --recursive --profile acme-prod-tf --region eu-central-1 | sort -k1,2 | tail -1 | awk '{print $4}')",
      "test -n \"$KEY\"",
      "curl -sS -o /dev/null -w '%%{http_code} %%{content_type}\\n' \"https://${module.cdn.domain_name}/$KEY\"",
    ])
  }
}

output "legacy_uploads" {
  description = "Files committed under public/<public_prefix>/ that Next serves today and CloudFront would bypass. Copied into the bucket by aws_s3_object.legacy_uploads, so the DNS switch needs no data migration."

  # `fileset` answers an EMPTY set for a directory that does not exist - it does
  # not error. Without this the one apply run from a checkout that lacks
  # public/<public_prefix>/ - a partial clone, a container that mounted only
  # terraform/ - plans to DESTROY every legacy object and reports success, and
  # the breakage only shows up as a 403 per image after the DNS switch.
  precondition {
    condition     = length(local.legacy_upload_files) > 0
    error_message = "public/${var.public_prefix}/ is empty or absent at ${local.legacy_uploads_dir}. Terraform reads the legacy uploads from the repository, so apply only from a full checkout; an empty set here would delete the objects already in the bucket rather than leave them alone."
  }

  value = {
    source_dir = "public/${var.public_prefix}/"
    count      = length(local.legacy_upload_files)
    keys       = [for f in local.legacy_upload_files : "${var.public_prefix}/${f}"]

    why_not_a_behaviour = "src/lib/storage/object-store.ts writes new team media under the same ${var.public_prefix}/teams/ prefix, so an ordered behaviour routing ${var.public_prefix}/teams/* back to the ALB would break every post-cutover upload"

    # Expect one `200 image/...` line per key. A 403 means the object is
    # missing: the bucket policy grants s3:GetObject and never s3:ListBucket, so
    # S3 cannot answer 404 for a key that is not there.
    prove_it = join(" && ", [
      for f in local.legacy_upload_files :
      "curl -sS -o /dev/null -w '%%{http_code} %%{content_type} ${f}\\n' https://${module.cdn.domain_name}/${var.public_prefix}/${f}"
    ])
  }
}

output "cloudfront_smoke_tests" {
  description = "Commands that verify the distribution end to end at its own name, before anything a user is on depends on it."
  value = {
    # Expect: HTTP/2 307 and a PATH-only Location. An absolute Location
    # containing ka-....on.aws would mean the app started deriving URLs from
    # Host (experimental.trustHostHeader, or a non-standalone server) and the
    # origin request policy has to be revisited before the DNS switch.
    auth_redirect_is_relative = "curl -sSI https://${module.cdn.domain_name}/dashboard | grep -i '^location:'   # expect: location: /auth/login"

    # Expect: 403 from CloudFront, NOT a 307. redirect-to-https would answer 307
    # here and preserve the method and body, i.e. it would COMPLETE a write whose
    # session cookie and body had already crossed the wire in plaintext.
    # https-only refuses instead.
    plaintext_is_refused = "curl -sS -o /dev/null -w '%%{http_code}\\n' -X POST http://${module.cdn.domain_name}/api/auth/login   # expect: 403"

    # Expect: 200 from the app through the CDN (health check needs no session).
    # Doubles as the pass/fail for the viewer-request function: a function that
    # throws, or that adds a disallowed header, fails CloudFront validation and
    # the edge answers 502 without reaching the origin at all.
    app_reachable = "curl -sS -o /dev/null -w '%%{http_code}\\n' https://${module.cdn.domain_name}/api/health/live   # expect: 200"

    # What the function actually does, proven rather than assumed. The event
    # feeds it a SPOOFED cloudfront-viewer-address (1.2.3.4:1) and a different
    # viewer ip; the output must contain 198.51.100.10 and must not contain
    # 1.2.3.4. CloudFront Functions are a global service - us-east-1.
    viewer_address_is_rewritten = join("; ", [
      "FN=${module.cdn.viewer_address_function_name}",
      "ET=$(aws cloudfront describe-function --name $FN --query ETag --output text --profile acme-prod-tf --region us-east-1)",
      "printf '%s' '{\"version\":\"1.0\",\"context\":{\"eventType\":\"viewer-request\"},\"viewer\":{\"ip\":\"198.51.100.10\"},\"request\":{\"method\":\"GET\",\"uri\":\"/\",\"querystring\":{},\"cookies\":{},\"headers\":{\"cloudfront-viewer-address\":{\"value\":\"1.2.3.4:1\"}}}}' > cf-event.json",
      "aws cloudfront test-function --name $FN --if-match $ET --stage LIVE --event-object fileb://cf-event.json --query 'TestResult.FunctionOutput' --output text --profile acme-prod-tf --region us-east-1   # expect 198.51.100.10, never 1.2.3.4",
    ])

    # The /_next/static/* behaviour, checked against a real asset rather than a
    # guessed path. Expect `cache-control: public, max-age=31536000, immutable`
    # and `x-cache: Miss from cloudfront` on the first run, `Hit from cloudfront`
    # on the second. A Miss that never becomes a Hit means the behaviour is not
    # matching and every chunk still reaches the ECS tasks.
    static_assets_are_cached = join(" && ", [
      "ASSET=$(curl -sS https://${module.cdn.domain_name}/auth/login | grep -o '/_next/static/[^\"]*' | head -1)",
      "test -n \"$ASSET\"",
      "curl -sSI \"https://${module.cdn.domain_name}$ASSET\" | grep -iE '^(x-cache|cache-control):'",
    ])
  }
}

# --- Origin isolation: what Terraform owns, and what it does not -------------
#
# `CloudFront-Viewer-Address` is unforgeable only while CloudFront is the only
# way to reach the origin. The distribution's viewer-request function makes it
# unforgeable for requests that go THROUGH the distribution; nothing makes it
# unforgeable for a request sent straight to the ALB.
#
# Terraform owns exactly one half of the fix - the header CloudFront adds. The
# security group, the listener and the one listener rule all belong to ECS
# Express Mode: `aws_ecs_express_gateway_service` exports neither the balancer
# nor the group, and a `terraform apply` will not restore anything changed here.
# So the other half is printed, not applied. It is NOT done until somebody runs
# it.
#
# One difference from staging's version of this list, and it is in step 6: the
# host-header condition is restated with the ALB's own name ONLY. staging also
# had to keep app-staging.example.com in there, because its DNS pointed at the
# load balancer. Prod's DNS points at the distribution and CloudFront sends the
# ORIGIN's Host, so app.example.com never appears in a request the ALB sees -
# adding it would be a condition that matches nothing.
output "origin_lockdown_commands" {
  description = "State of the CloudFront-only-origin controls, and the operator commands for the half Terraform cannot own. Nothing here is applied by terraform apply."
  value = {
    # Structural, asserted by module.cdn's own precondition: the header is still
    # written by the function and still forwarded by the origin request policy.
    viewer_address_forwarded = module.cdn.viewer_address_forwarded

    # Ours: is CloudFront sending the shared secret yet?
    #
    # `nonsensitive` on a BOOLEAN, deliberately, and it is the narrowest thing
    # that works. The flag is `var.origin_verify_secret != ""`, and Terraform
    # propagates sensitivity through any derivation - so without this the plan
    # fails outright ("Output refers to sensitive values") and the only fix on
    # offer is marking the whole output sensitive, which hides the ten operator
    # commands below and defeats the only reason this output exists. What is
    # unwrapped is "a secret is configured": one bit, already visible to anyone
    # who can read the CloudFront distribution. The secret VALUE never appears
    # here - step 1 generates it into a shell variable and step 6 passes
    # `$SECRET`, unexpanded by Terraform.
    #
    # staging/env/outputs.tf has carried this since it was written; prod lost it
    # in the port, which is why `terraform plan` on prod/env exited 1 with a
    # complete plan attached.
    header_name       = module.cdn.origin_verify_header_name
    header_being_sent = nonsensitive(module.cdn.origin_verify_header_set)

    # Not ours: a human's assertion that the ALB now refuses everything else.
    origin_attested_locked = var.origin_locked_to_cloudfront

    # Ordered, and the order is the safety. Steps 3-6 make the ALB stop
    # answering direct traffic, so they belong AFTER app_domain already resolves
    # to the distribution - not before, or production goes dark.
    steps = [
      "0. Precondition: custom_domain_enabled is true, ${var.app_domain} resolves to ${module.cdn.domain_name}, and `terraform output cloudfront_smoke_tests` is green. Do not start otherwise.",
      "1. SECRET=$(openssl rand -hex 32); export TF_VAR_origin_verify_secret=\"$SECRET\"   # keep it for step 6; it also has to survive into every later apply",
      "2. terraform apply   # CloudFront starts sending ${module.cdn.origin_verify_header_name}. Inert until step 6 - the ALB ignores headers it does not match on",
      "3. LB=$(aws elbv2 describe-load-balancers --region eu-central-1 --profile acme-prod-tf --query 'LoadBalancers[0].LoadBalancerArn' --output text); SG=$(aws elbv2 describe-load-balancers --region eu-central-1 --profile acme-prod-tf --load-balancer-arns \"$LB\" --query 'LoadBalancers[0].SecurityGroups[0]' --output text); PL=$(aws ec2 describe-managed-prefix-lists --region eu-central-1 --profile acme-prod-tf --filters Name=prefix-list-name,Values=com.amazonaws.global.cloudfront.origin-facing --query 'PrefixLists[0].PrefixListId' --output text)",
      "4. aws ec2 authorize-security-group-ingress --region eu-central-1 --profile acme-prod-tf --group-id \"$SG\" --ip-permissions \"IpProtocol=tcp,FromPort=443,ToPort=443,PrefixListIds=[{PrefixListId=$PL,Description=CloudFront origin-facing}]\"   # ADD before revoking, never after",
      "5. aws ec2 describe-security-group-rules --region eu-central-1 --profile acme-prod-tf --filters Name=group-id,Values=\"$SG\" --query 'SecurityGroupRules[?IsEgress==`false`].[SecurityGroupRuleId,CidrIpv4,CidrIpv6,FromPort]' --output table   # then revoke the 0.0.0.0/0 and ::/0 rows: aws ec2 revoke-security-group-ingress --group-id \"$SG\" --security-group-rule-ids <ids>",
      "6. LSN=$(aws elbv2 describe-listeners --region eu-central-1 --profile acme-prod-tf --load-balancer-arn \"$LB\" --query 'Listeners[?Port==`443`].ListenerArn' --output text); RULE=$(aws elbv2 describe-rules --region eu-central-1 --profile acme-prod-tf --listener-arn \"$LSN\" --query 'Rules[?Priority!=`default`].RuleArn' --output text); aws elbv2 modify-rule --region eu-central-1 --profile acme-prod-tf --rule-arn \"$RULE\" --conditions 'Field=host-header,HostHeaderConfig={Values=[${local.alb_domain_name}]}' \"Field=http-header,HttpHeaderConfig={HttpHeaderName=${module.cdn.origin_verify_header_name},Values=[$SECRET]}\"   # modify-rule REPLACES the whole condition list - restating the host-header condition is mandatory, or Express's single rule stops matching its own name and everything falls into the listener's 404 default. Only the ALB's own name belongs here: CloudFront sends the ORIGIN's Host, never the viewer's",
      "7. curl -sS --max-time 10 -o /dev/null -w '%%{http_code}\\n' https://${local.alb_domain_name}/api/health/live   # expect a TIMEOUT (prefix list). A 200 means steps 4-5 did not take and the origin is still open",
      "8. curl -sS -o /dev/null -w '%%{http_code}\\n' https://${var.app_domain}/api/health/live   # expect 200 - the same request through the CDN still works",
      "9. terraform apply -var origin_locked_to_cloudfront=true -var cloudfront_in_front_of_alb=true   # one apply, both flags: variables.tf refuses the second without the first",
      "10. curl -sS -o /dev/null -H 'CloudFront-Viewer-Address: 1.2.3.4:1' https://${var.app_domain}/api/health/live, then read the task's own log for that request in ${module.web.log_group}   # it must never attribute the request to 1.2.3.4. This is the ONLY check that proves the header survives to the origin AND that the function's delete won",
      "ROLLBACK: re-apply with cloudfront_in_front_of_alb=false and origin_locked_to_cloudfront=false FIRST (that puts the app back on hops=0 and stops it trusting the header), then re-open the security group. The reverse order leaves hops=1 on an open origin, which is the one combination worth avoiding.",
    ]
  }
}

output "inngest_wiring" {
  description = "State of the Inngest wiring on the ECS tasks. While secrets_injected is false, /api/inngest answers 500 and no scheduled job runs."
  value = {
    secrets_injected = var.inngest_secrets_uploaded
    serve_endpoint   = "${var.app_url}/api/inngest"
    serve_origin_env = var.app_url

    # In order. Step 1 first, because a task definition that names a secret
    # which does not exist does not start - it is not a degraded start.
    to_enable = [
      "1. AWS_PROFILE=acme-prod-tf node scripts/aws/upload-app-secrets.mjs prod <file>   # the file needs INNGEST_EVENT_KEY and INNGEST_SIGNING_KEY lines; delete it afterwards",
      "2. aws secretsmanager describe-secret --secret-id acme/prod/INNGEST_SIGNING_KEY --profile acme-prod-tf --region eu-central-1   # repeat for INNGEST_EVENT_KEY; BOTH must resolve before step 3",
      "3. terraform apply -var inngest_secrets_uploaded=true",
      "4. curl -sS -o /dev/null -w '%%{http_code}\\n' -X PUT ${var.app_url}/api/inngest   # expect 200; registers the app with Inngest Cloud. A 500 here means the keys did not reach the tasks",
      "5. the Inngest dashboard must then list, for app id 'acme', as many functions as src/inngest/functions/index.ts exports - count it rather than trusting a number written down here",
      "NOTE: these are PROD Inngest keys from a prod Inngest environment. Reusing staging's would make one Inngest app id serve two deployments, and a reminder scheduled by one would be delivered against the other's data",
    ]
  }
}
