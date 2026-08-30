terraform {
  backend "s3" {
    bucket       = "acme-tfstate-111111111111-eu-central-1"
    key          = "env/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    kms_key_id   = "arn:aws:kms:eu-central-1:111111111111:alias/acme-tfstate"
    use_lockfile = true
  }
}
