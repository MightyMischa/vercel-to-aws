# Bootstrap — the one chicken-and-egg step

This root module creates the S3 bucket and KMS key that hold Terraform state for
the account. Its **own** state cannot start in that bucket, so the first apply
runs with local state and is migrated afterwards. This is the only place in the
repository where Terraform ever runs without a remote backend.

Done once per account (acme-staging: 2026-08-26). To repeat for a new account:

```powershell
$env:AWS_PROFILE = "acme-staging-tf"      # the Terraform operator permission set
cd terraform/staging/bootstrap

terraform init                               # no backend.tf yet → local state
terraform apply                              # creates bucket + key
terraform output                             # note state_kms_key_arn

# now add backend.tf (bucket, key = bootstrap/terraform.tfstate, kms_key_id)
terraform init -migrate-state                # answer "yes" to copy local → S3
aws s3 ls s3://acme-tfstate-<account>-eu-central-1/bootstrap/   # confirm the object exists
Remove-Item terraform.tfstate, terraform.tfstate.backup           # only after the listing above
```

Never `terraform destroy` here: the bucket and the key carry `prevent_destroy`,
and the bucket holds every other root module's state.
