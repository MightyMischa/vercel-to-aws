terraform {
  backend "s3" {
    bucket       = "acme-tfstate-222222222222-eu-central-1"
    key          = "bootstrap/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    kms_key_id   = "arn:aws:kms:eu-central-1:222222222222:key/325273d3-75fe-4f58-a617-e923d18717bc"
    use_lockfile = true
  }
}
