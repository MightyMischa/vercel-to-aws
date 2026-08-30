output "state_bucket" {
  value = module.state_backend.bucket
}

output "state_kms_key_arn" {
  value = module.state_backend.kms_key_arn
}
