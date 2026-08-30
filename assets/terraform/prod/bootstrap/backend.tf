# The bootstrap ran on 2026-08-29: the bucket, the CMK and the alias exist and
# the state has been migrated into S3, so this file is committed exactly as
# terraform/staging/bootstrap/backend.tf is. It could not be committed BEFORE
# that first apply - this root creates the bucket its own state lives in - which
# is why it shipped as backend.tf.example until now.
#
# kms_key_id is the CMK's ALIAS ARN, not its key ARN. The alias is created by
# modules/state-backend (alias/acme-tfstate) and is therefore knowable before
# the key exists, which is what lets ../platform and ../env commit a COMPLETE
# backend block instead of one an operator has to fill in from an output. The
# S3 backend validates the value as a KMS key ARN and accepts an alias ARN
# (verified with terraform 1.15.8: a non-KMS ARN is rejected at `init` with
# "Invalid KMS Key ARN" before any credential is read, this one is not).
terraform {
  backend "s3" {
    bucket       = "acme-tfstate-111111111111-eu-central-1"
    key          = "bootstrap/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    kms_key_id   = "arn:aws:kms:eu-central-1:111111111111:alias/acme-tfstate"
    use_lockfile = true
  }
}
