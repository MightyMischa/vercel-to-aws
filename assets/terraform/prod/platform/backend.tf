# Complete as committed: the CMK is addressed by the alias modules/state-backend
# creates, so nothing here depends on a value only ../bootstrap can produce.
terraform {
  backend "s3" {
    bucket       = "acme-tfstate-111111111111-eu-central-1"
    key          = "platform/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    kms_key_id   = "arn:aws:kms:eu-central-1:111111111111:alias/acme-tfstate"
    use_lockfile = true
  }
}
