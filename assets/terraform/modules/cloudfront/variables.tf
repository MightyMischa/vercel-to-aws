variable "environment" {
  description = "ACME environment (staging | prod); scopes the distribution comment and the OAC name."
  type        = string
}

variable "alb_domain_name" {
  description = "Hostname of the ECS Express load balancer, without a scheme (ka-....eu-central-1.on.aws). It is also the Host header CloudFront sends, which is what the Express listener rule matches on."
  type        = string

  validation {
    condition     = !can(regex("^https?://", var.alb_domain_name))
    error_message = "alb_domain_name is a hostname, not a URL - strip the scheme."
  }
}

variable "uploads_bucket_regional_domain_name" {
  description = "bucket_regional_domain_name of the uploads bucket. Regional, not global: the global name answers a redirect for the first requests after bucket creation and CloudFront would cache it."
  type        = string
}

# REQUIRED, with no default on purpose. The same prefix has to hold in three
# places - this behaviour's path pattern, the bucket policy and the IAM
# statement in modules/s3-uploads, and PUBLIC_PREFIX in
# src/lib/storage/object-store.ts - and a default here would be a fourth
# independent copy that agrees only by luck. The env root declares it once
# (staging/env/variables.tf) and passes it to both modules.
variable "public_prefix" {
  description = "Path prefix served from the bucket instead of the app, without slashes. Declared once in the env root and passed to this module and modules/s3-uploads; must equal PUBLIC_PREFIX in src/lib/storage/object-store.ts."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.public_prefix))
    error_message = "public_prefix must be a single lowercase path segment without slashes."
  }
}

variable "price_class" {
  description = "PriceClass_100 is Europe + North America. The audience is German clubs."
  type        = string
  default     = "PriceClass_100"

  validation {
    condition     = contains(["PriceClass_100", "PriceClass_200", "PriceClass_All"], var.price_class)
    error_message = "price_class must be PriceClass_100, PriceClass_200 or PriceClass_All."
  }
}

# --- Origin isolation: the half this module can do ---------------------------
#
# `CloudFront-Viewer-Address` is only unforgeable while CloudFront is the only
# way to reach the origin. The viewer-request function in main.tf gives one
# writer per request THROUGH the distribution; nothing there constrains a
# request that goes straight to the ALB, and app_domain still resolves to it.
#
# Two controls close that, and neither is fully ours:
#
#   a. The ALB security group restricted to the AWS-managed prefix list
#      com.amazonaws.global.cloudfront.origin-facing. Express Mode creates that
#      security group, this configuration never sees its id, and the resource
#      does not export the load balancer - so this is an operator command, and
#      `origin_lockdown_commands` in outputs.tf prints it rather than pretending
#      otherwise.
#   b. A secret header CloudFront adds and the ALB listener rule requires. This
#      variable is the CloudFront side of (b), which IS ours; the listener rule
#      is not, for the same reason as (a).
#
# (a) alone is nearly enough - the prefix list is every CloudFront origin-facing
# address, so it still admits any other AWS customer's distribution pointed at
# this ALB, which is exactly what (b) rules out.
variable "origin_verify_secret" {
  description = "Shared secret CloudFront sends as X-Origin-Verify on every ALB origin request. Empty (default) omits the header entirely. Set it and the ALB listener-rule condition in the SAME step - the header is inert until the rule requires it, and the rule 404s everything the moment it requires a header CloudFront is not sending. Readable by anyone with cloudfront:GetDistribution or the state bucket: a second factor, not a credential."
  type        = string
  default     = ""
  sensitive   = true

  validation {
    # 32 chars because it is guessed, not cracked - it travels on every origin
    # request and never expires. Short enough to type is short enough to try.
    condition     = var.origin_verify_secret == "" || length(var.origin_verify_secret) >= 32
    error_message = "origin_verify_secret must be at least 32 characters, or empty to omit the header."
  }
}

# --- Custom domain: OFF, and off is the point --------------------------------
#
# Leaving both of these empty is what makes stage 1 safe. The distribution
# answers only at its own *.cloudfront.net name, app-staging.example.com keeps
# resolving to the ALB, and the CDN can be exercised end to end without any
# path a user is on depending on it.
#
# Turning it on is a THREE-part operator step, not a variable flip:
#   1. Request an ACM certificate for the hostname IN us-east-1 - CloudFront
#      reads certificates from that Region only, wherever the origin lives.
#      That needs a second provider (`provider "aws" { alias = "us_east_1" }`),
#      which is deliberately not declared while it would have nothing to do.
#   2. Validate it: the example.com zone is at All-Inkl, not Route 53, so the
#      CNAME is entered by hand (same as the ALB certificate in staging/env).
#   3. Repoint app-staging.example.com from the ALB to the distribution, and
#      only then set cloudfront_in_front_of_alb = true - see
#      staging/env/variables.tf, where getting the order wrong is a rate-limit
#      bypass rather than a cosmetic inconsistency. That one flag moves
#      TRUSTED_PROXY_HOPS and TRUST_CLOUDFRONT_VIEWER_ADDRESS together, which
#      is deliberate: hops=1 with the trust flag still off is the combination
#      that must never ship.
variable "aliases" {
  description = "Alternate domain names. EMPTY in stage 1. Setting this requires acm_certificate_arn and a DNS change; see the comment above."
  type        = list(string)
  default     = []

  validation {
    # Cross-variable validation, allowed from Terraform 1.9 and pinned by the
    # roots' required_version. CloudFront refuses the default certificate as
    # soon as an alternate domain name exists, and it says so only at apply.
    condition     = length(var.aliases) == 0 || var.acm_certificate_arn != ""
    error_message = "An alias needs acm_certificate_arn: CloudFront cannot serve an alternate domain name with the *.cloudfront.net certificate."
  }
}

variable "acm_certificate_arn" {
  description = "ARN of a certificate IN us-east-1 covering every alias. Empty means the *.cloudfront.net certificate, which is stage 1."
  type        = string
  default     = ""

  validation {
    condition     = var.acm_certificate_arn == "" || can(regex("^arn:aws:acm:us-east-1:", var.acm_certificate_arn))
    error_message = "CloudFront reads certificates from us-east-1 only; an eu-central-1 ARN is rejected at apply with a less obvious error."
  }
}
