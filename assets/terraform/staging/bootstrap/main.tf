# acme-staging (222222222222) — bootstrap layer.
# Creates the state bucket + CMK that every other root module of this account
# uses. Its own state starts local and is migrated into the bucket it created
# (see README.md). Apply with AWS_PROFILE=acme-staging-tf.

locals {
  account_id = "222222222222"
  tags = {
    Environment = "staging"
    Project     = "acme"
    Owner       = "platform-team"
  }
}

provider "aws" {
  region              = "eu-central-1"
  allowed_account_ids = [local.account_id]

  default_tags {
    tags = local.tags
  }
}

module "state_backend" {
  source = "../../modules/state-backend"
}
