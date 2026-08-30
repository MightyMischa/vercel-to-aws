# acme-prod (111111111111) - bootstrap layer.
# Creates the state bucket + CMK that every other root module of this account
# uses. Its own state starts local and is migrated into the bucket it created
# (see README.md). Apply with AWS_PROFILE=acme-prod-tf.
#
# Identical in shape to terraform/staging/bootstrap on purpose: the state
# backend is the one layer where "prod is different" would be a liability
# rather than a feature. The differences that matter to prod all live in
# ../env; here only the account id and the Environment tag change.

locals {
  account_id = "111111111111"
  tags = {
    Environment = "prod"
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
