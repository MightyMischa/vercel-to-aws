# Bootstrap - the one chicken-and-egg step (acme-prod)

This root module creates the S3 bucket and KMS key that hold Terraform state for
account 111111111111. Its **own** state cannot start in that bucket, so the first
apply runs with local state and is migrated afterwards. This is the only place in
the repository where Terraform ever runs without a remote backend.

> **Done on 2026-08-29.** 9 resources added; the state now lives at
> `s3://acme-tfstate-111111111111-eu-central-1/bootstrap/terraform.tfstate`
> (21764 bytes), `terraform plan` is empty, and the local state files are gone.
> `backend.tf` is committed, exactly as `terraform/staging/bootstrap/backend.tf`
> is, so a fresh clone needs none of the steps below. They are kept as the
> record of what was run, and for the next account.

```powershell
$env:AWS_PROFILE = "acme-prod-tf"          # the Terraform operator permission set
cd terraform/prod/bootstrap

terraform init                               # no backend.tf yet -> local state
terraform apply                              # creates bucket + key + alias
terraform output                             # note state_kms_key_arn

Move-Item backend.tf.example backend.tf      # already complete; nothing to fill in
terraform init -migrate-state                # answer "yes" to copy local -> S3
aws s3 ls s3://acme-tfstate-111111111111-eu-central-1/bootstrap/ --profile acme-prod-tf
Remove-Item terraform.tfstate, terraform.tfstate.backup   # only after the listing above
```

`-migrate-state` prompts for a yes; `-force-copy` answers it, which is what a
non-interactive run needs.

Never `terraform destroy` here: the bucket and the key carry `prevent_destroy`,
and the bucket holds every other root module's state.

## The one thing that differs from staging/bootstrap

`backend.tf` addresses the CMK by its **alias ARN**
(`arn:aws:kms:eu-central-1:111111111111:alias/acme-tfstate`) rather than by the
key ARN staging pins. The key's UUID does not exist until this module has run,
so a key ARN cannot be committed ahead of time; the alias name is fixed by
`modules/state-backend`. That is what lets `../platform/backend.tf` and
`../env/backend.tf` be committed complete rather than as templates an operator
edits between two applies - the single most forgettable step in the sequence.
