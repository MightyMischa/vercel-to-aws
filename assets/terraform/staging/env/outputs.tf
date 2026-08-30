output "account_id" {
  value = data.aws_caller_identity.current.account_id
}

output "vpc_id" {
  value = module.network.vpc_id
}

output "public_subnet_ids" {
  description = "For the migrate RunTask and the Express service network_configuration."
  value       = module.network.public_subnet_ids
}

output "app_security_group_id" {
  description = "For the migrate RunTask and the Express service network_configuration."
  value       = module.network.app_security_group_id
}

output "db_address" {
  value = module.db.address
}

output "db_master_user_secret_arn" {
  description = "RDS-managed {username,password} secret — read by the migrate task, rotated by RDS."
  value       = module.db.master_user_secret_arn
}

output "ecs_cluster_name" {
  value = aws_ecs_cluster.this.name
}

output "migrate_task_definition_family" {
  value = aws_ecs_task_definition.migrate.family
}

output "dbtools_task_definition_family" {
  description = "Run the repository's database gates with this family, overriding the command."
  value       = aws_ecs_task_definition.dbtools.family
}

output "migrate_log_group" {
  value = aws_cloudwatch_log_group.migrate.name
}

# Ready-to-run command for the operator (the RunTask workflow does the same).
output "migrate_run_task_command" {
  value = join(" ", [
    "aws ecs run-task --profile acme-staging-tf --region eu-central-1",
    "--cluster ${aws_ecs_cluster.this.name}",
    "--task-definition ${aws_ecs_task_definition.migrate.family}",
    "--launch-type FARGATE",
    "--network-configuration 'awsvpcConfiguration={subnets=[${join(",", module.network.public_subnet_ids)}],securityGroups=[${module.network.app_security_group_id}],assignPublicIp=ENABLED}'",
  ])
}

output "web_endpoints" {
  description = "URLs Express Mode created for the web service."
  value       = module.web.endpoints
}

output "web_log_group" {
  value = module.web.log_group
}

output "cloudfront_domain_name" {
  description = "The distribution's own name. In stage 1 this is the ONLY way to reach it - app_domain still resolves to the load balancer, so this is what a CDN smoke test uses."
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

# Stage 1's one honest asymmetry, printed rather than left to be discovered:
# the app WRITES to S3 and stores a relative /<public_prefix>/<key> URL, but
# app_domain still resolves to the ALB, where that path 404s. The bytes are
# retrievable — through the distribution's own name, which is what makes the
# phase-5 criterion ("an upload lands in S3 and is retrievable via CloudFront")
# provable today instead of after the DNS switch.
output "uploads_read_path" {
  description = "How to retrieve an upload in stage 1, and why it is not yet the hostname users are on."
  value = {
    writes_to          = module.uploads.bucket_name
    stored_url_shape   = "/${var.public_prefix}/<key>  (relative — no rewrite needed at the DNS switch)"
    retrievable_at     = "https://${module.cdn.domain_name}/${var.public_prefix}/<key>"
    not_retrievable_at = "${var.app_url}/${var.public_prefix}/<key>  — 404 for anything written after this apply: app_domain still resolves to the ALB, where /${var.public_prefix}/* is served by Next's static handler out of the image's own public/ directory and next.config.js declares no rewrite"
    resolved_by        = "the alias + certificate + DNS step in modules/cloudfront/variables.tf, together with cloudfront_in_front_of_alb = true"

    # The mirror image of the line above. It used to be an operator step; it is
    # now aws_s3_object.legacy_uploads in main.tf, so the objects exist from the
    # first apply and the DNS switch needs no data step at all. See
    # `terraform output legacy_uploads` for what was copied and how to check it.
    image_baked_legacy_files = "handled by aws_s3_object.legacy_uploads — ${length(local.legacy_upload_files)} object(s) copied from public/${var.public_prefix}/ at apply time"

    # Upload through the APP (app_domain), then read back through the CDN.
    # Uploading through the CDN name works too, but the session cookie is
    # host-scoped, so it would mean logging in there first.
    #
    # `test -n "$KEY"` is load-bearing, not a nicety: with nothing uploaded
    # yet the listing is empty and the curl below would request the
    # distribution ROOT, which the DEFAULT behaviour serves from the app - a
    # 200 text/html that reads like a pass while proving nothing about S3.
    # The chain is joined with && , so an empty key stops it instead.
    prove_it = join(" && ", [
      "KEY=$(aws s3 ls s3://${module.uploads.bucket_name}/${var.public_prefix}/ --recursive --profile acme-staging-tf --region eu-central-1 | sort -k1,2 | tail -1 | awk '{print $4}')",
      "test -n \"$KEY\"",
      "curl -sS -o /dev/null -w '%%{http_code} %%{content_type}\\n' \"https://${module.cdn.domain_name}/$KEY\"",
    ])
  }
}

# The legacy set, named rather than described, because "7 files" was a number
# somebody counted once. This one is derived from the repository at plan time,
# so it cannot drift from what the image bakes in.
output "legacy_uploads" {
  description = "Files committed under public/<public_prefix>/ that Next serves today and CloudFront would bypass. Copied into the bucket by aws_s3_object.legacy_uploads, so the DNS switch needs no data migration."

  # `fileset` answers an EMPTY set for a directory that does not exist - it does
  # not error (verified in `terraform console`). Without this the one apply run
  # from a checkout that lacks public/<public_prefix>/ - a partial clone, a
  # container that mounted only terraform/ - plans to DESTROY every legacy
  # object and reports success, and the breakage only shows up as a 403 per
  # image after the DNS switch. The condition is static, so it fails at plan.
  precondition {
    condition     = length(local.legacy_upload_files) > 0
    error_message = "public/${var.public_prefix}/ is empty or absent at ${local.legacy_uploads_dir}. Terraform reads the legacy uploads from the repository, so apply only from a full checkout; an empty set here would delete the objects already in the bucket rather than leave them alone."
  }

  value = {
    source_dir = "public/${var.public_prefix}/"
    count      = length(local.legacy_upload_files)
    keys       = [for f in local.legacy_upload_files : "${var.public_prefix}/${f}"]

    # Why Terraform and not a runbook line: new team media lands under the SAME
    # `teams/` key prefix, so no CloudFront path pattern can separate legacy
    # from new — the split has to be per object.
    why_not_a_behaviour = "src/lib/storage/object-store.ts writes new team media under the same ${var.public_prefix}/teams/ prefix, so an ordered behaviour routing ${var.public_prefix}/teams/* back to the ALB would break every post-cutover upload"

    # Expect one `200 image/...` line per key. A 403 means the object is
    # missing: the bucket policy grants s3:GetObject and never s3:ListBucket,
    # so S3 cannot answer 404 for a key that is not there.
    prove_it = join(" && ", [
      for f in local.legacy_upload_files :
      "curl -sS -o /dev/null -w '%%{http_code} %%{content_type} ${f}\\n' https://${module.cdn.domain_name}/${var.public_prefix}/${f}"
    ])
  }
}

# Proof for the one claim the CDN configuration rests on: the app's auth
# redirects do not carry a hostname, so sending the ORIGIN's Host (the custom
# allExcept-Host origin request policy in modules/cloudfront/main.tf) costs
# nothing and needs no operator edit to the Express listener rule. Run these
# against the distribution after every apply that changes the image or the
# origin request policy.
output "cloudfront_smoke_tests" {
  description = "Commands that verify the distribution end to end at its own name, while app_domain still points at the ALB."
  value = {
    # Expect: HTTP/2 307 and a PATH-only Location. An absolute Location
    # containing ka-....on.aws would mean the app started deriving URLs from
    # Host (experimental.trustHostHeader, or a non-standalone server) and the
    # origin request policy has to be revisited before the DNS switch.
    auth_redirect_is_relative = "curl -sSI https://${module.cdn.domain_name}/dashboard | grep -i '^location:'   # expect: location: /auth/login"

    # Expect: 403 from CloudFront, NOT a 307. redirect-to-https would answer
    # 307 here and preserve the method and body (AWS documents that explicitly
    # for POST/PUT/DELETE/OPTIONS/PATCH on HTTP/1.1+), i.e. it would COMPLETE a
    # write whose session cookie and body had already crossed the wire in
    # plaintext. https-only refuses instead. See the default behaviour's
    # viewer_protocol_policy in modules/cloudfront/main.tf.
    plaintext_is_refused = "curl -sS -o /dev/null -w '%%{http_code}\\n' -X POST http://${module.cdn.domain_name}/api/auth/login   # expect: 403"

    # Expect: 200 from the app through the CDN (health check needs no session).
    #
    # This one doubles as the pass/fail for the viewer-request function: a
    # CloudFront Function that throws, or that adds a disallowed header, fails
    # CloudFront validation and the edge answers 502 instead of reaching the
    # origin at all. A 200 here means the function ran clean.
    app_reachable = "curl -sS -o /dev/null -w '%%{http_code}\\n' https://${module.cdn.domain_name}/api/health/live   # expect: 200"

    # What the function actually does, proven rather than assumed. The event
    # feeds it a SPOOFED cloudfront-viewer-address (1.2.3.4:1) and a different
    # viewer ip; the output must contain 198.51.100.10 and must not contain
    # 1.2.3.4. CloudFront Functions are a global service - us-east-1.
    #
    # What this proves and what it does NOT, stated because the difference is
    # the whole trust decision. It proves the FUNCTION: a client-sent copy is
    # dropped and the value is the terminated connection's address. It does not
    # prove that the header survives to the ORIGIN - only a request through the
    # distribution can show that, and the app reads the header only while
    # TRUST_CLOUDFRONT_VIEWER_ADDRESS is already true, so that half is verified
    # in the flip step, not before it: after cloudfront_in_front_of_alb = true,
    # send one request through the CDN carrying a spoofed
    # `cloudfront-viewer-address: 1.2.3.4:1` and confirm the task's own logs
    # never attribute it to 1.2.3.4.
    #
    # The failure mode if it does NOT survive is fail-safe rather than
    # exploitable, which is why the flip is still allowed to go first: the
    # function deleted the viewer's copy and no policy re-adds one, so the app
    # sees no header at all and falls back to X-Forwarded-For at hops=1 - which
    # is the correct index for a request that genuinely came through CloudFront.
    # The residual exposure is a request that BYPASSES the CDN and reaches the
    # ALB directly, i.e. exactly the operator step recorded on
    # cloudfront_in_front_of_alb in variables.tf.
    viewer_address_is_rewritten = join("; ", [
      "FN=${module.cdn.viewer_address_function_name}",
      "ET=$(aws cloudfront describe-function --name $FN --query ETag --output text --profile acme-staging-tf --region us-east-1)",
      "printf '%s' '{\"version\":\"1.0\",\"context\":{\"eventType\":\"viewer-request\"},\"viewer\":{\"ip\":\"198.51.100.10\"},\"request\":{\"method\":\"GET\",\"uri\":\"/\",\"querystring\":{},\"cookies\":{},\"headers\":{\"cloudfront-viewer-address\":{\"value\":\"1.2.3.4:1\"}}}}' > cf-event.json",
      "aws cloudfront test-function --name $FN --if-match $ET --stage LIVE --event-object fileb://cf-event.json --query 'TestResult.FunctionOutput' --output text --profile acme-staging-tf --region us-east-1   # expect 198.51.100.10, never 1.2.3.4",
    ])

    # The /_next/static/* behaviour, checked against a real asset rather than a
    # guessed path: pull one out of the login page's HTML, then look at the
    # edge's own verdict. Expect `cache-control: public, max-age=31536000,
    # immutable` and `x-cache: Miss from cloudfront` on the first run,
    # `Hit from cloudfront` on the second. A Miss that never becomes a Hit
    # means the behaviour is not matching and every chunk is still reaching the
    # single ECS task.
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
# unforgeable for a request sent straight to the ALB, and app_domain resolves to
# that ALB today.
#
# Terraform owns exactly one half of the fix — the header CloudFront adds. The
# security group, the listener and the one listener rule all belong to ECS
# Express Mode: `aws_ecs_express_gateway_service` exports neither the balancer
# nor the group, and a `terraform apply` will not restore anything changed here
# (docs/operations/aws-staging-db-runbook.md, "Two things about this ALB that
# Terraform does not own"). So the other half is printed, not applied. It is NOT
# done until somebody runs it.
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
    # propagates sensitivity through any derivation — so without this the whole
    # output has to be marked sensitive, which hides the ten operator commands
    # below and defeats the only reason this output exists. What is unwrapped is
    # "a secret is configured": one bit, already visible to anyone who can read
    # the CloudFront distribution. The secret VALUE never appears here — step 1
    # generates it into a shell variable and step 6 passes `$SECRET`, unexpanded
    # by Terraform.
    header_name       = module.cdn.origin_verify_header_name
    header_being_sent = nonsensitive(module.cdn.origin_verify_header_set)

    # Not ours: a human's assertion that the ALB now refuses everything else.
    origin_attested_locked = var.origin_locked_to_cloudfront

    # Ordered, and the order is the safety. Steps 3-6 make the ALB stop
    # answering direct traffic, so they belong AFTER app_domain already resolves
    # to the distribution (the three-part DNS switch in
    # modules/cloudfront/variables.tf) - not before, or staging goes dark.
    steps = [
      "0. Precondition: app_domain resolves to ${module.cdn.domain_name} and `terraform output cloudfront_smoke_tests` is green. Do not start otherwise.",
      "1. SECRET=$(openssl rand -hex 32); export TF_VAR_origin_verify_secret=\"$SECRET\"   # keep it for step 6; it also has to survive into every later apply",
      "2. terraform apply   # CloudFront starts sending ${module.cdn.origin_verify_header_name}. Inert until step 6 - the ALB ignores headers it does not match on",
      "3. LB=$(aws elbv2 describe-load-balancers --region eu-central-1 --profile acme-staging-tf --query 'LoadBalancers[0].LoadBalancerArn' --output text); SG=$(aws elbv2 describe-load-balancers --region eu-central-1 --profile acme-staging-tf --load-balancer-arns \"$LB\" --query 'LoadBalancers[0].SecurityGroups[0]' --output text); PL=$(aws ec2 describe-managed-prefix-lists --region eu-central-1 --profile acme-staging-tf --filters Name=prefix-list-name,Values=com.amazonaws.global.cloudfront.origin-facing --query 'PrefixLists[0].PrefixListId' --output text)",
      "4. aws ec2 authorize-security-group-ingress --region eu-central-1 --profile acme-staging-tf --group-id \"$SG\" --ip-permissions \"IpProtocol=tcp,FromPort=443,ToPort=443,PrefixListIds=[{PrefixListId=$PL,Description=CloudFront origin-facing}]\"   # ADD before revoking, never after",
      "5. aws ec2 describe-security-group-rules --region eu-central-1 --profile acme-staging-tf --filters Name=group-id,Values=\"$SG\" --query 'SecurityGroupRules[?IsEgress==`false`].[SecurityGroupRuleId,CidrIpv4,CidrIpv6,FromPort]' --output table   # then revoke the 0.0.0.0/0 and ::/0 rows: aws ec2 revoke-security-group-ingress --group-id \"$SG\" --security-group-rule-ids <ids>",
      "6. LSN=$(aws elbv2 describe-listeners --region eu-central-1 --profile acme-staging-tf --load-balancer-arn \"$LB\" --query 'Listeners[?Port==`443`].ListenerArn' --output text); RULE=$(aws elbv2 describe-rules --region eu-central-1 --profile acme-staging-tf --listener-arn \"$LSN\" --query 'Rules[?Priority!=`default`].RuleArn' --output text); aws elbv2 modify-rule --region eu-central-1 --profile acme-staging-tf --rule-arn \"$RULE\" --conditions 'Field=host-header,HostHeaderConfig={Values=[${local.alb_domain_name},${var.app_domain}]}' \"Field=http-header,HttpHeaderConfig={HttpHeaderName=${module.cdn.origin_verify_header_name},Values=[$SECRET]}\"   # modify-rule REPLACES the whole condition list - restating the host-header condition is mandatory, or Express's single rule stops matching its own name and everything falls into the listener's 404 default",
      "7. curl -sS --max-time 10 -o /dev/null -w '%%{http_code}\\n' https://${local.alb_domain_name}/api/health/live   # expect a TIMEOUT (prefix list). A 200 means steps 4-5 did not take and the origin is still open",
      "8. curl -sS -o /dev/null -w '%%{http_code}\\n' https://${var.app_domain}/api/health/live   # expect 200 - the same request through the CDN still works",
      "9. terraform apply -var origin_locked_to_cloudfront=true -var cloudfront_in_front_of_alb=true   # one apply, both flags: variables.tf refuses the second without the first",
      "10. curl -sS -o /dev/null -H 'CloudFront-Viewer-Address: 1.2.3.4:1' https://${var.app_domain}/api/health/live, then read the task's own log for that request in ${module.web.log_group}   # it must never attribute the request to 1.2.3.4. This is the ONLY check that proves the header survives to the origin AND that the function's delete won",
      "ROLLBACK: re-apply with cloudfront_in_front_of_alb=false and origin_locked_to_cloudfront=false FIRST (that puts the app back on hops=0 and stops it trusting the header), then re-open the security group. The reverse order leaves hops=1 on an open origin, which is the one combination worth avoiding.",
    ]
  }
}

# Whether the five schedules that moved off vercel.json in this phase can run
# at all. They cannot while this says false — with NODE_ENV=production and no
# INNGEST_DEV the SDK stays in cloud mode, and with no signing key
# /api/inngest answers 500, so Inngest can neither register the app nor invoke
# a function.
output "inngest_wiring" {
  description = "State of the Inngest wiring on the ECS task, and the exact steps that make phase 5's fifth success criterion reachable."
  value = {
    secrets_injected = var.inngest_secrets_uploaded
    serve_endpoint   = "${var.app_url}/api/inngest"
    serve_origin_env = var.app_url

    # In order. Step 1 first, because a task definition that names a secret
    # which does not exist does not start — it is not a degraded start.
    to_enable = [
      "1. AWS_PROFILE=acme-staging-tf node scripts/aws/upload-app-secrets.mjs staging <file>   # the file needs INNGEST_EVENT_KEY and INNGEST_SIGNING_KEY lines; delete it afterwards",
      "2. aws secretsmanager describe-secret --secret-id acme/staging/INNGEST_SIGNING_KEY --profile acme-staging-tf --region eu-central-1   # repeat for INNGEST_EVENT_KEY; BOTH must resolve before step 3",
      "3. terraform apply -var inngest_secrets_uploaded=true",
      "4. curl -sS -o /dev/null -w '%%{http_code}\\n' -X PUT ${var.app_url}/api/inngest   # expect 200; registers the app with Inngest Cloud. A 500 here means the keys did not reach the task",
      "5. the Inngest dashboard must then list, for app id 'acme', as many functions as src/inngest/functions/index.ts exports - count it rather than trusting a number written down here",
    ]
  }
}

output "ecs_task_role_arn" {
  description = "Identity of the application process (distinct from the task EXECUTION role in the platform layer)."
  value       = module.uploads.task_role_arn
}

output "valkey_url" {
  description = "The app's VALKEY_URL. rediss://, because ElastiCache Serverless has no plaintext port."
  value       = module.valkey.url
}

output "certificate_arn" {
  value = aws_acm_certificate.app.arn
}

output "dns_records_to_create" {
  description = "Enter these two at the DNS host (All-Inkl KAS). The first proves ownership to ACM, the second points the name at the service."
  value = {
    validation = {
      type  = one(aws_acm_certificate.app.domain_validation_options).resource_record_type
      name  = one(aws_acm_certificate.app.domain_validation_options).resource_record_name
      value = one(aws_acm_certificate.app.domain_validation_options).resource_record_value
    }
    service = {
      type = "CNAME"
      name = "${var.app_domain}."
      # The endpoint carries a scheme; a CNAME takes a hostname. Same value the
      # CDN uses as its origin, hence the shared local.
      value = "${local.alb_domain_name}."
    }
  }
}

# --- Phase 6: scheduled jobs -------------------------------------------------

output "cron_schedule_group" {
  description = "EventBridge schedule group holding the application's cron schedules."
  value       = module.cron.schedule_group_name
}

output "cron_log_group" {
  description = "Where every run-cron-job line lands. The P1 criterion is proven from here, not from a dashboard."
  value       = aws_cloudwatch_log_group.cron.name
}

output "cron_verify_commands" {
  description = "List the schedules, fire one immediately, and read the job's own log line."
  value       = module.cron.verify_commands
}

output "ops_alerts_topic_arn" {
  description = "SNS topic the cron alarms publish to. Subscribe an address with -var ops_alert_email=..., then confirm the mail AWS sends."
  value       = aws_sns_topic.ops_alerts.arn
}
