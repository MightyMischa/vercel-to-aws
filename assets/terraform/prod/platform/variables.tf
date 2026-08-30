# The GitHub Environment whose jobs may assume the two OIDC roles. It is a
# variable here, where staging hardcodes the string, for one specific reason:
# the trust condition is an EXACT `sub` match
# (repo:acme-org/acme-app:environment:<name>) and the repository's
# production environment is recorded as being named `Production` with a capital
# P, while every workflow file writes `production`
# (docs/architecture/aws-migration-assessment.md, the note above §11.3).
#
# One of those two is wrong and the failure mode is identical either way: the
# publish job gets `Not authorized to perform sts:AssumeRoleWithWebIdentity`
# and nothing in Terraform, the workflow or IAM says which casing was expected.
# So the value is a variable that can be corrected in one place, and the exact
# claim to compare against is printed by `terraform output oidc_trust_subject`.
#
# Settled empirically on 2026-08-28, before the first prod apply:
#   gh api repos/acme-org/acme-app/environments --jq '.environments[].name'
#   -> Preview, Production, staging
# The repository's production environment is `Production` with a capital P, so
# that is the default here and `.github/workflows/ecr-publish-prod.yml` writes
# the same string. The trust policy is an exact StringEquals with no wildcard;
# a casing mismatch fails as "Not authorized to perform
# sts:AssumeRoleWithWebIdentity" with nothing saying which casing was expected.
variable "github_environment" {
  description = "GitHub Environment whose jobs may assume the publisher and migrate roles. Matched exactly, case included."
  type        = string
  default     = "Production"

  validation {
    condition     = length(var.github_environment) > 0
    error_message = "github_environment must not be empty; an empty name would trust every environment-less job in the repository."
  }
}

# --- DNS (phase 6, P7) -------------------------------------------------------

# The zone lives in the PLATFORM layer, not in env, and in the prod account
# rather than management. Three reasons, in order of weight:
#
#   1. It must outlive an env rebuild. `terraform/README.md` describes env as
#     "may be destroyed to save money"; a DNS zone that disappears with it would
#      take the domain down and hand back a new set of nameservers on recreate.
#   2. There is exactly ONE zone for example.com, and it holds records for both
#      environments (app.example.com and app-staging.example.com). Putting it in
#      staging would make production's domain depend on the throwaway account.
#   3. CLAUDE.md keeps the management account workload-free.
#
# The staging record is therefore written here too, pointing at staging's ALB.
# That is not a layering violation - it is the consequence of one domain.
variable "dns_zone_enabled" {
  description = "Create the example.com hosted zone. Stays false until dns_records carries the full record set from the All-Inkl export: zone and records land in ONE apply, so a half-filled zone that something might be delegated to never exists."
  type        = bool
  default     = false
}

variable "dns_domain" {
  description = "Apex of the hosted zone."
  type        = string
  default     = "example.com"
}

# Every record from the All-Inkl export EXCEPT the apex NS and SOA, which Route
# 53 creates with the zone and which are the delegation itself.
#
# Getting this set complete is the whole risk of the migration, and the records
# that break are never the ones being worked on: the MX that stops inbound mail,
# or resend._domainkey that makes transactional mail start failing DKIM two days
# later with no error anywhere in the application. Probing DNS finds only what
# you already knew to ask for. The export is the source; probing is the check.
#
# scripts/aws/dns-parity-check.mjs asks both the old and the new nameservers for
# every record in this zone and refuses to pass on a difference. It proves this
# set is CORRECT; only the export proves it is COMPLETE. Both halves are needed.
variable "dns_records" {
  description = "Record set for the hosted zone, keyed by \"<name> <TYPE>\" (name without the trailing dot; use the apex domain itself for apex records)."
  type = map(object({
    name   = string
    type   = string
    ttl    = number
    values = list(string)
  }))
  default = {}

  validation {
    condition     = alltrue([for k, v in var.dns_records : !contains(["NS", "SOA"], upper(v.type)) || v.name != "example.com"])
    error_message = "The apex NS and SOA records are created by Route 53 with the zone and must not be declared here; declaring them fights the delegation."
  }
}
