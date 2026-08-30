output "ecr_app_repository_url" {
  value = module.ecr.app_repository_url
}

output "ecr_buildcache_repository_url" {
  value = module.ecr.buildcache_repository_url
}

output "github_publisher_role_arn" {
  description = "role-to-assume for the prod image-publish workflow; it is not a secret."
  value       = module.github_oidc.publisher_role_arn
}

output "ecs_infrastructure_role_arn" {
  value = module.ecs_express_roles.infrastructure_role_arn
}

output "ecs_execution_role_arn" {
  value = module.ecs_express_roles.execution_role_arn
}

output "github_migrate_role_arn" {
  description = "role-to-assume for the migration RunTask workflow."
  value       = module.github_migrate_runtask.role_arn
}

# The exact string both roles compare the OIDC token's `sub` claim against.
# Printed rather than described because the one thing that can be wrong about it
# is invisible: a case difference between the GitHub Environment's stored name
# and what the workflow writes (see variables.tf). Compare this against the
# claim a real job actually presents before the first publish - the check is in
# ../README.md, "Settle the GitHub Environment casing".
output "oidc_trust_subject" {
  description = "The sub claim the ECR publisher and migrate roles require, verbatim."
  value       = "repo:acme-org/acme-app:environment:${var.github_environment}"
}

# --- DNS (phase 6, P7) -------------------------------------------------------

output "dns_zone_id" {
  description = "Hosted zone id, for scripts/aws/dns-parity-check.mjs --zone-id."
  value       = var.dns_zone_enabled ? aws_route53_zone.main[0].zone_id : ""
}

output "dns_nameservers" {
  description = "The four nameservers to set at the registrar - but ONLY after dns-parity-check passes. The delegation propagates for up to 48 hours and cannot be hurried back."
  value       = var.dns_zone_enabled ? aws_route53_zone.main[0].name_servers : []
}

output "dns_next_steps" {
  description = "The order the zone migration has to happen in, printed so it is not reconstructed from memory at the wrong moment."
  value = var.dns_zone_enabled ? [
    "1. node scripts/aws/dns-parity-check.mjs --zone-id ${aws_route53_zone.main[0].zone_id} --old ns1.registrar.example --profile acme-prod-tf",
    "2. every record must read OK. A MISMATCH means the new zone answers differently and the delegation must NOT move.",
    "3. the check cannot see a record that exists at All-Inkl and was never copied - reconcile against the zone export for that half.",
    "4. only then, at the registrar: replace ns5/ns2.registrar.example with the four names in dns_nameservers.",
    "5. propagation is up to 48 h. Watch MX and resend._domainkey specifically: mail failures are silent and delayed.",
    ] : [
    "dns_zone_enabled is false. Fill var.dns_records from the All-Inkl export and flip it in the same change, so a half-filled zone never exists.",
  ]
}
