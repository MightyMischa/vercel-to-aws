output "state_bucket" {
  value = module.state_backend.bucket
}

output "state_kms_key_arn" {
  description = "The CMK's key ARN. The platform and env backends address the same key by its ALIAS instead, because the alias is knowable before this ever runs - see ../README.md."
  value       = module.state_backend.kms_key_arn
}
