# terraform/prod — acme-prod (111111111111)

The production account's three root modules. Read `../README.md` first: the
layout, the three state keys, the tag policy and the "nothing by console" rule
are the same here, and only what is different is repeated below.

```
terraform/prod/
├── bootstrap/   state bucket + CMK        → state key bootstrap/   (local state on the first apply only)
├── platform/    ECR, OIDC trust, ECS roles → state key platform/
└── env/         network, data, service     → state key env/
```

- Account `111111111111`, Region `eu-central-1`, CLI profile **`acme-prod-tf`**
  (permission set `AcmeTerraformOperator`). `aws sso login --profile acme`
  refreshes it. Never apply with `AWSAdministratorAccess`.
- Every root pins `allowed_account_ids = ["111111111111"]`; a plan aimed at
  staging fails before it reads anything.

## Apply order

The order is also the dependency order between the state keys, so it is not a
preference.

```powershell
$env:AWS_PROFILE = "acme-prod-tf"

# 1. bootstrap — once per account, local state first. See bootstrap/README.md.
terraform -chdir=terraform/prod/bootstrap init
terraform -chdir=terraform/prod/bootstrap apply
#    then: Move-Item backend.tf.example backend.tf ; terraform init -migrate-state

# 2. platform — registry, OIDC trust, ECS roles. Survives an env rebuild.
terraform -chdir=terraform/prod/platform init
terraform -chdir=terraform/prod/platform apply

# 3. env — network, database, tasks, service, cache, uploads, CDN.
terraform -chdir=terraform/prod/env init
terraform -chdir=terraform/prod/env apply `
  -var web_image_tag=prod-<sha> `
  -var migrate_image_tag=prod-<sha>-migrate `
  -var dbtools_image_tag=prod-<sha>-dbtools
```

Unlike staging, `platform/backend.tf` and `env/backend.tf` are committed
complete: they address the state CMK by its **alias** ARN
(`alias/acme-tfstate`), which is known before the key exists. Nothing has to be
pasted in between two applies.

## Prod-specific preconditions

Each of these makes an apply fail, or makes the environment start and be wrong,
if it is not true first.

### 1. The application secrets must exist before `env` is applied

The ECS agent resolves **every** entry in a container's `secrets` list before the
container starts. A name with no secret behind it is not an unset variable, it is
a task that never starts (`ResourceInitializationError`).

```powershell
AWS_PROFILE=acme-prod-tf node scripts/aws/create-app-secrets.mjs prod
```

creates the thirteen the task definition already names. They are **prod's own
values** — the script generates them; staging's are never copied. The
third-party credentials (Stripe, Resend, Anthropic, Turnstile, VAPID, Sentry) go
in with `scripts/aws/upload-app-secrets.mjs prod` and are then added to
`optional_secret_names` — in that order, never the reverse.
`terraform output secrets_before_go_live` prints both lists and what breaks per
missing name.

### 2. The three prod images must be published before `env` is applied

`web_image_tag`, `migrate_image_tag` and `dbtools_image_tag` have **no
defaults**. Staging defaults them because staging was built incrementally; prod
is stood up against an artefact that already ran somewhere else, and a default
would mean nobody chose the commit production is on.

The images must be built with `NEXT_PUBLIC_APP_URL=https://app.example.com` —
that value is inlined into the client bundle at build time, so a staging image
cannot be promoted, and `app_url` here has to match what the image was built
with.

There is no `ecr-publish-prod.yml` yet; see "Still to wire" below.

### 3. `acme_app` has to exist in the database before the service is healthy

The web container connects as `acme_app`, never as the master user — the
master is `rds_superuser` and bypasses every RLS policy. The role is created by
`scripts/aws/bootstrap-app-role.mjs`, which runs as the `acme-dbtools-prod`
task family because the instance is reachable only from inside the VPC.

**The first apply of `env` therefore has to be two applies, and the order above
is not executable as one.** `aws_ecs_task_definition.migrate` and `.dbtools` are
created BY the same apply that creates `module.web`, so on a fresh instance
every web task fails its health check: `/api/health` is a READINESS probe that
answers 503 while Postgres is unreachable, and on a database with no migrations
and no `acme_app` it always is. Staging never hit this because it was stood up
incrementally (assessment §11.2: phase 3 was network + database + the migrate
task, phase 4 added the service); prod applies all of it at once by design.

```powershell
# 1. Everything the two one-off tasks need, and the tasks themselves.
#
#    CORRECTED 2026-08-29, by running it twice and watching it fail twice. The
#    original list was `-target` on the two task definitions only, on the belief
#    that Terraform would pull their dependencies in. It pulls in what they
#    genuinely depend on - the VPC, the private subnets, the database, the log
#    group - and nothing else, because nothing else is an edge in the graph:
#
#      * the CLUSTER. A task DEFINITION is cluster-independent; only RunTask
#        names a cluster. Step 2 had nothing to run in.
#      * the execution role's READ on the RDS master secret. It hangs off the
#        role, not the task definition. Without it the task dies at container
#        start with ResourceInitializationError, which names nothing.
#      * the PUBLIC half of the network - internet gateway, public subnets,
#        routes, the app security group. There is no NAT gateway here, so every
#        RunTask needs assignPublicIp=ENABLED, and that needs a subnet with a
#        route to an IGW. Without it the task cannot even pull its image.
#
#    So step 1 names all five. It is still not the full apply: no service, no
#    Valkey, no uploads bucket, no CloudFront.
terraform -chdir=terraform/prod/env apply `
  -target=module.network `
  -target=aws_ecs_cluster.this `
  -target=aws_iam_role_policy.execution_read_db_master_secret `
  -target=aws_ecs_task_definition.migrate `
  -target=aws_ecs_task_definition.dbtools `
  -var web_image_tag=prod-<sha> `
  -var migrate_image_tag=prod-<sha>-migrate `
  -var dbtools_image_tag=prod-<sha>-dbtools

# NOTE: a -target apply does NOT write root outputs, so
# `terraform output migrate_run_task_command` is empty until step 3. Build the
# RunTask by hand from `aws ecs describe-subnets` / `describe-security-groups`,
# or read the values out of this plan.

# 2. Migrations, then the role. Both are RunTask; without a NAT gateway both
#    need assignPublicIp=ENABLED. Address the Terraform-owned revision
#    explicitly (`:<revision>`) - run-task without one takes the newest ACTIVE
#    revision, which is how acme-dbtools-staging went stale and failed as an
#    empty log stream.
#      ... run acme-migrate-prod
#      ... run acme-dbtools-prod with
#          node scripts/aws/bootstrap-app-role.mjs

# 3. The full apply. The service now has a database it can log in to.
terraform -chdir=terraform/prod/env apply `
  -var web_image_tag=prod-<sha> `
  -var migrate_image_tag=prod-<sha>-migrate `
  -var dbtools_image_tag=prod-<sha>-dbtools
```

Do NOT run `scripts/aws/rls-cross-tenant-probe.mjs` without
`DATABASE_APP_PASSWORD` in its environment once step 2 has run. Its cleanup used
to revoke `acme_app`'s login unconditionally; it now restores the real
credential when that variable is present, and the `acme-dbtools-prod` task
definition injects it - but a hand-built RunTask override that drops it would
still strip the credential the web tasks authenticate with, visible only as
failed database connections in the task logs.

### 4. Two tasks assume a shared rate limiter

`task_count` is 2. That is only correct while Valkey is genuinely shared; the
store degrades to an in-memory one without erroring, and at two tasks that
doubles every rate limit. Run the staging Valkey gate first
(`docs/operations/aws-staging-db-runbook.md`, "Valkey — the gate") and then
`terraform output two_task_preconditions` here.

### 5. Two ALB settings Terraform does not own

Express Mode creates the load balancer, so these are CLI steps and will not come
back from an apply. Check them after anything that recreates the service:

- **Idle timeout 350 s.** The default is 60 s and `run-daily` budgets 300 s, so a
  long job would have its connection cut mid-flight.
- **The listener rule.** Express writes exactly one, matching its own
  `ka-….on.aws` host. Prod does **not** need a second hostname in it —
  CloudFront sends the origin's Host, not the viewer's — but the origin-lockdown
  step rewrites that rule and `modify-rule` replaces the whole condition list.
  `terraform output origin_lockdown_commands` prints the exact command.

### 6. Production data arrives by dump and restore. There is no seed

Nothing in this directory loads fixtures, and that is deliberate rather than
incidental: there is no seed task family, no `pnpm db:seed` RunTask and no
`--demo` flag anywhere. A seed path that exists is a seed path that can be run
against production.

## The app.example.com cutover

`custom_domain_enabled` is **false** by default, and today it also cannot be
true. `app.example.com` is a CNAME to Vercel; a CAA lookup chases aliases
(RFC 8659 §3) and the Vercel target publishes four `0 issue` records naming
sectigo, letsencrypt, globalsign and pki.goog. An `issue` tag restricts ordinary
non-wildcard issuance (§4.2), and ACM is authorized only by `amazon.com`,
`amazontrust.com`, `awstrust.com` or `amazonaws.com` — so **ACM cannot issue for
that name until the CNAME is replaced.** The error is `CAA_ERROR` and it looks
exactly like a wrong DNS entry.

So the environment is built and verified WITHOUT the alias:

- the distribution answers at its own `*.cloudfront.net` name,
- `terraform output cloudfront_smoke_tests` exercises every behaviour there,
- and `app.example.com` keeps being served by Vercel until the day it moves.

There is **no `us-east-1` provider alias in this configuration**, and there will
not be one while the certificate cannot exist: a provider block cannot be made
conditional, so declaring it would configure a second AWS provider on every plan
of every unrelated change. The certificate is requested out of band and its ARN
comes in as `cloudfront_certificate_arn`; `terraform output
custom_domain_status` prints the command.

The three ways out, in the order they should be considered:

- **A — move the zone to Route 53.** `app.example.com` becomes an ALIAS A record
  to the distribution, CAA resolves against `example.com` (which publishes none),
  ACM issues normally, and the record can be cut over *after* the certificate
  exists. The only option with no user-visible gap.
- **B — keep All-Inkl and accept a gap.** Delete the Vercel CNAME, point the name
  at the distribution (CAA then chases to `*.cloudfront.net`, which authorizes
  `amazon.com`), validate the certificate, then apply with
  `-var custom_domain_enabled=true`. Between the DNS change and that apply,
  CloudFront answers 403 for an alias it does not yet serve.
- **C — run on a sibling name,** as staging does. It works, and it is the option
  that quietly becomes permanent.

Only after the alias is live does the origin lockdown make sense:
`cloudfront_in_front_of_alb` refuses to be true without both
`origin_locked_to_cloudfront` and `custom_domain_enabled`, because at hops=1 an
unlocked origin lets anyone who reaches the ALB directly write their own
rate-limit key.

## Settle the GitHub Environment casing before the first prod publish

Both OIDC roles trust an **exact** `sub` claim,
`repo:acme-org/acme-app:environment:<name>`. The assessment records the
repository's production environment as being named `Production` while every
workflow writes `production`
(`docs/architecture/aws-migration-assessment.md`, the note above §11.3). One of
those is wrong, and either way the failure is
`Not authorized to perform sts:AssumeRoleWithWebIdentity` with nothing saying
which casing was expected.

`terraform output oidc_trust_subject` in `platform/` prints the exact string the
roles require. Compare it against the claim a real job presents — print
`${{ toJSON(github) }}`'s environment, or read the `sub` out of a token in a
throwaway job — and set `-var github_environment=<name>` to match. Do it before
the first publish, not during it.

## `terraform destroy` on `prod/env` — what it would and would not take

There is no plan-time block. Terraform has no way to express one that a
variable can control: `lifecycle { prevent_destroy = ... }` accepts only a
literal, so making it true here would also make it true for staging, where
destroying `env/` is the documented way to stop paying for an idle
environment (assessment §9.3). The protection prod has is therefore
`deletion_protection = true` on the database, and that protection is real but
it is **not** a guard on the whole root.

What that means concretely, if someone runs `terraform destroy` here:

- **The database survives.** RDS refuses the delete API call, so the destroy
  fails with `InvalidParameterCombination` on that resource.
- **Everything Terraform reached first does not.** The destroy graph tears
  down what it can before it gets to RDS: the ECS Express service and its
  managed load balancer, the CloudFront distribution, the Valkey cache, the
  task definitions, the uploads bucket's configuration. Production is down at
  that point, and CloudFront alone takes tens of minutes to recreate and
  propagate.
- **So the outcome is an outage with the data intact**, not a clean refusal.
  Recovery is `terraform apply` plus the CloudFront propagation wait, plus
  redoing the two ALB steps Terraform does not own (see the runbook).

Do not run it. If an environment genuinely has to be torn down, destroy the
individual resources deliberately, in a reviewed order, with the database
last and its snapshot verified first.

## What differs from `terraform/staging`, and why

| | staging | prod | why |
|---|---|---|---|
| VPC CIDR | `10.40.0.0/16` | `10.20.0.0/16` | identical CIDRs can never be peered or share a transit gateway, and the choice is only makeable at creation |
| RDS class | `db.t4g.micro` | `db.t4g.small` | assessment §7.2 |
| Multi-AZ | off | off, **as a flag** | deferred to after go-live; `multi_az` is modifiable in place, so promoting it keeps the endpoint and the data |
| PITR | 7 days | **35 days** | the recoverable event is a bad migration noticed late, not a lost instance |
| Org backup vault | off | **on** (`Backup=daily`) | vault copies survive a deleted instance and a compromised account; PITR does not |
| `deletion_protection` | false | **true** | staging's §9.3 destroy lever does not exist here |
| `skip_final_snapshot` | true | **false** | even a deliberate, deprotected delete leaves `acme-prod-final` |
| RDS `apply_immediately` | true | **false** | a production modification is a maintenance action; pass `-var db_apply_immediately=true` per change |
| Web tasks | 1 | **2** | assessment §9.2 wants 2, and one task makes every task replacement total downtime. The shared rate-limit counter that 2 depends on was measured on staging on 2026-08-28 (429 from attempt 6 with both tasks serving, i.e. `limit`, not `limit × tasks`). Confirm `rateLimitStore: "ok"` on this environment's own /api/health before it carries traffic |
| Container Insights | disabled | **enabled** | ~3 $/month against being blind during the first incident |
| Web log retention | 30 d | **90 d** | an incident found at quarter end still has its request logs |
| Migration log retention | 30 d | **365 d** | it is the record of what changed the schema of production data |
| Uploads version retention | 30 d | **90 d** | athlete and club photographs; the window should outlast a season break |
| Valkey ceilings | 1 GB / 5 000 ECPU | **5 GB / 15 000 ECPU** | ceilings, not reservations — a real ISR cache alongside the counters |
| ECR retention | 20 `staging-*` images | **60 `prod-*` images** | one commit publishes three images under the prefix, so 20 is six commits of rollback |
| Image tags | defaulted | **required** | prod is applied against an artefact that already ran; a default is a commit nobody chose |
| ACM certificates | one, eu-central-1, for the ALB | **none in this configuration** | CloudFront reaches the ALB at the ALB's own name, so the only certificate needed is at the edge, in us-east-1 |
| DNS records | two (validation + service) | **one** (service) | same reason |
| `cloudfront_in_front_of_alb` | needs `origin_locked_to_cloudfront` | **also needs `custom_domain_enabled`** | pointing DNS at a distribution that does not claim the name yields 403 at the edge |
| Seed / fixtures | seed data assumed | **none anywhere** | production data arrives once, by dump and restore |

## Still to wire

- **CI validate.** `.github/workflows/terraform-validate.yml` runs
  `terraform fmt -check -recursive terraform`, which already covers this
  directory, but its `validate` matrix lists only the three staging roots. The
  three prod roots have to be added to that matrix.
- **`ecr-publish-prod.yml`.** There is no workflow publishing `prod-<sha>`,
  `prod-<sha>-migrate` and `prod-<sha>-dbtools`. It is `ecr-publish-staging.yml`
  with the `production` GitHub environment, the prod publisher role, and
  `NEXT_PUBLIC_APP_URL=https://app.example.com`.
- **`migrate-prod.yml`.** The prod equivalent of `migrate-staging.yml`, pointed
  at `acme-migrate-prod` in cluster `acme-prod`. Note that required
  reviewers are unavailable on a private repository without Enterprise
  (assessment, above §11.3), so the approval gate stays a manual
  `workflow_dispatch` until that is resolved.
