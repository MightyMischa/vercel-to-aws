# terraform/ — ACME infrastructure as code

Everything in AWS is created here, nothing by console. The AWS landing zone
(organisation, accounts, Control Tower, Identity Center) predates this directory
and is documented in `CLAUDE.md` → "AWS landing zone"; the target architecture and
rollout phases are in `docs/architecture/aws-migration-assessment.md` §5 / §11.2.

## Layout

```
terraform/
├── modules/                  reusable building blocks, no provider config
│   ├── state-backend/        S3 bucket + CMK for remote state (one per account)
│   ├── github-oidc/          OIDC provider + ECR publisher role for GitHub Actions
│   ├── ecr/                  acme (immutable) + acme-buildcache (mutable)
│   ├── ecs-express-roles/    ECS Express infrastructure + task execution roles
│   ├── network/              VPC, subnets, app + db security groups
│   ├── rds-postgres/         PostgreSQL instance, subnet + parameter group
│   ├── ecs-express-service/  the web service (ALB, scaling, logs, secrets)
│   ├── s3-uploads/           private uploads bucket + the ECS TASK role
│   ├── valkey/               ElastiCache Serverless, app-SG-only ingress
│   └── cloudfront/           CDN: ALB origin (no cache) + /_next/static/* and
│                             /uploads/* (cached) + the viewer-address function
├── staging/                  one directory per AWS ACCOUNT, three root modules each
│   ├── bootstrap/            state bucket + key          → state key bootstrap/
│   ├── platform/             registry, OIDC, roles       → state key platform/
│   └── env/                  network, data, ECS service  → state key env/
└── probe/                    Dockerfile for the pipeline probe image
```

Three root modules per account, three state keys in one bucket
(`acme-tfstate-<account>-eu-central-1`). The split exists for one reason:
`terraform destroy` on `env/` is the documented way to stop paying for an idle
staging (assessment §9.3), and it must never take the image registry, the CI
trust anchor or the ECS infrastructure role with it.

## Running it

- Identity: the `AcmeTerraformOperator` permission set, CLI profile
  `acme-staging-tf` (`aws sso login --profile acme` refreshes it). It is
  PowerUser plus IAM writes, and it cannot create IAM users or touch SSO /
  Control Tower roles. Never apply with `AWSAdministratorAccess`.
- Every root pins `allowed_account_ids`; a plan against the wrong account fails
  before it reads anything.
- Order on a fresh account: `bootstrap` (see its README — the only local-state
  step) → `platform` → `env`.
- Locking is Terraform's native S3 lockfile (`use_lockfile = true`); there is no
  DynamoDB table. A second concurrent `apply` fails with a lock error, which is
  the intended behaviour.
- `.github/workflows/terraform-validate.yml` runs `fmt -check` and `validate` on
  every change under `terraform/`. Plans and applies are operator-run; there is
  no apply-from-CI yet.

## OpenTofu — evaluated 2026-08-29, deliberately deferred

Asked because Terraform moved to BUSL 1.1 in 2023 and OpenTofu is the open fork.

**There is no licence problem.** BUSL permits internal use: HashiCorp's own
licence FAQ answers "Can I host the HashiCorp products as a service internal to
my organization?" with yes. What it forbids is a competitive offering — selling
Terraform as a hosted service, embedding it in a competing product, selling paid
support for it. None of that is us, commercially or in CI.

**Portability was checked, not assumed:**

| | |
|---|---|
| in use | HashiCorp Terraform v1.15.8, `required_version = ">= 1.10, < 2.0"` |
| the risk | `use_lockfile = true` in all six backends (S3-native locking, not DynamoDB) |
| verdict | OpenTofu supports `use_lockfile` since **1.10**, same syntax |
| divergence | none: the tree uses no `moved`, `removed`, `import` or `check` blocks |

So the configuration is portable and the move would be cheap.

**Deferred anyway, and the reason is timing rather than technology.** Switching
binaries mid-cutover, across six state files and a half-built prod environment,
trades a non-problem for a real risk. The proof that a migration worked is an
empty `tofu plan` in every root — and that proof is only available when nothing
is half-applied.

When it is quiet: install `tofu`, `tofu init -migrate-state` per root, and
require an empty plan in all six before deleting anything. Do bootstrap last; it
is the one holding the other five.

## Tags

`default_tags` on every provider: `Environment`, `Project=acme`, `Owner` — the
keys the organisation tag policy `acme-tagging` declares. The policy reports
non-compliance, it does not block, so `default_tags` is the actual enforcement.

## Conventions

- Image tags are prefix-first: `staging-<sha>` (runtime) and
  `staging-<sha>-migrate` (Prisma CLI + migrations), later `prod-<sha>`;
  `pipeline-probe-<sha>` was the phase-1 probe — ECR lifecycle rules match on
  prefixes only, so the `staging-*` rule (last 20) now keeps 10 pairs.
- The BuildKit cache lives in `acme-buildcache`, one tag per branch
  (`main`, `feat-…`), written by `.github/workflows/ecr-publish-staging.yml`.
- Secrets for a task live in Secrets Manager under `acme/<environment>/*`; the
  execution role reads exactly that path.
- Commit `.terraform.lock.hcl`; never commit state, plans or `.terraform/`.
