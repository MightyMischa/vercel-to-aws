output "domain_name" {
  description = "The *.cloudfront.net name. In stage 1 this is the ONLY way to reach the distribution - app-staging.example.com still resolves to the ALB."
  value       = aws_cloudfront_distribution.this.domain_name
}

output "distribution_arn" {
  description = "Goes into the uploads bucket policy: it is what limits the OAC grant to this one distribution."
  value       = aws_cloudfront_distribution.this.arn
}

output "distribution_id" {
  description = "For `aws cloudfront create-invalidation` when a cached /uploads/* object has to be dropped early."
  value       = aws_cloudfront_distribution.this.id
}

output "hosted_zone_id" {
  description = "CloudFront's fixed zone id, for an ALIAS record. Unused while the zone lives at All-Inkl, which can only do CNAME."
  value       = aws_cloudfront_distribution.this.hosted_zone_id
}

output "viewer_address_function_name" {
  description = "The viewer-request function that writes CloudFront-Viewer-Address. `aws cloudfront test-function` against this name is the one check that proves the header exists before TRUST_CLOUDFRONT_VIEWER_ADDRESS is ever set to true."
  value       = aws_cloudfront_function.viewer_address.name
}

output "origin_request_policy_id" {
  description = "The custom allExcept-Host policy the default behaviour uses. Named here because the managed Managed-AllViewerExceptHostHeader is NOT interchangeable with it: a managed policy cannot be the single writer of CloudFront-Viewer-Address."
  value       = aws_cloudfront_origin_request_policy.app.id
}

# --- The structural half of the trust decision, asserted rather than assumed --
#
# TRUST_CLOUDFRONT_VIEWER_ADDRESS=true is only defensible while THREE separate
# pieces of this module still hold together, and each of them can be broken by
# an edit that looks harmless and produces no error:
#
#   - narrowing the origin request policy to `whitelist`, or adding the header
#     to the `allExcept` exclusion list, silently STRIPS it before the origin
#     ("Otherwise, CloudFront removes this header before making the request to
#     the origin" - the AWS sample quoted in main.tf);
#   - dropping the `delete` from the function leaves a viewer's own copy
#     standing next to ours, which is the exact spoof the flag would then trust;
#   - detaching the function from the default behaviour leaves the policy
#     forwarding whatever the viewer sent, which is worse than not reading the
#     header at all.
#
# None of the three is a type error, a lint failure or a test failure, and the
# app cannot tell the difference at runtime - the header simply becomes a lie or
# a blank. So it is asserted here, on an output whose precondition Terraform
# evaluates on every plan: break any of the three and NO apply of this
# configuration succeeds, whatever the flag is set to.
#
# The value is deliberately a constant. This says nothing about whether the
# ORIGIN is reachable without CloudFront - Terraform cannot see that, and
# `origin_lockdown_commands` in staging/env/outputs.tf is where that half lives.
output "viewer_address_forwarded" {
  description = "True while this module still forwards a function-written CloudFront-Viewer-Address to the origin. Structural only: it says nothing about whether the ALB can be reached without going through CloudFront, which is the other half of the trust decision."
  value       = true

  precondition {
    condition = alltrue([
      aws_cloudfront_origin_request_policy.app.headers_config[0].header_behavior == "allExcept",
      !contains(
        [for h in aws_cloudfront_origin_request_policy.app.headers_config[0].headers[0].items : lower(h)],
        "cloudfront-viewer-address",
      ),
      strcontains(aws_cloudfront_function.viewer_address.code, "delete request.headers['cloudfront-viewer-address']"),
      strcontains(aws_cloudfront_function.viewer_address.code, "event.viewer.ip"),
      # Matched on the function's NAME inside the ARN rather than on ARN
      # equality: `arn` and `live_stage_arn` differ by a stage qualifier, and a
      # precondition that fails on that distinction would block every apply of
      # this configuration over a difference that is not the one being checked.
      anytrue([
        for a in aws_cloudfront_distribution.this.default_cache_behavior[0].function_association :
        a.event_type == "viewer-request" && strcontains(a.function_arn, ":function/${aws_cloudfront_function.viewer_address.name}")
      ]),
    ])
    error_message = "CloudFront-Viewer-Address is no longer both written and forwarded: the origin request policy must stay allExcept without the header in its exclusion list, the viewer-request function must still delete the inbound copy and write event.viewer.ip, and it must still be associated with the default cache behaviour. Fix that before any apply - src/lib/request-context.ts trusts this header outright when TRUST_CLOUDFRONT_VIEWER_ADDRESS=true."
  }
}

output "origin_verify_header_name" {
  description = "Header CloudFront adds to every ALB origin request while origin_verify_secret is set. The ALB listener rule has to require this exact name; taking it from here keeps the operator command from drifting off the resource."
  value       = local.origin_verify_header
}

output "origin_verify_header_set" {
  description = "Whether CloudFront is actually sending the shared secret yet. FALSE means the ALB listener rule must NOT require it - a rule demanding a header nobody sends 404s every request."
  value       = var.origin_verify_secret != ""
}
