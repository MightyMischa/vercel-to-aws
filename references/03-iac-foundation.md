# 03-iac-foundation.md — phase 1, the IaC and pipeline foundation

**Effort: 1 day. Reversible: yes** — that is the point of the layout below.

This phase proves the **pipe**, not the cargo. Its deliverable is a `hello-world` image in
the registry, pushed by a CI run with **no repository secret at all**. Your application is
not built here and must not be: a container problem and a trust problem produce the same
red X, and coupling them means debugging both at once. Rule 2 of the skill exists because
the original plan coupled them.

---

## The three state keys, and why the split is not cosmetic

Three root modules per account, three keys in one bucket:

```
terraform/
├── modules/                 reusable, no provider config
├── <account>/bootstrap/     state bucket + CMK        → key bootstrap/terraform.tfstate
├── <account>/platform/      registry, OIDC, roles     → key platform/terraform.tfstate
└── <account>/env/           network, data, service    → key env/terraform.tfstate
```

`terraform destroy` on `env/` is the documented way to stop paying for an idle staging.
The split exists so that destroy cannot take three things with it:

1. **the image registry** — destroying it deletes every rollback target you have;
2. **the CI trust anchor** — the OIDC provider and the two roles GitHub assumes. Recreating
   them is fine; recreating them *while* the pipeline is the thing you are trying to fix is
   not;
3. **the ECS infrastructure role** — it is **immutable once a service references it**.
   Changing it forces a service replacement. So it can never live in the layer that gets
   rebuilt.

Reason 3 is the one that survives in production, where "destroy the env to save money" is
not a lever anyone will ever pull. Keep the split in prod anyway, for reason 3 alone.

---

## Bootstrap: the only chicken-and-egg step

`bootstrap/` creates the bucket its own state lives in, so its first apply runs on **local
state** and migrates itself afterwards. This is the only place in the tree where Terraform
ever runs without a remote backend.

```powershell
$env:AWS_PROFILE = "<project>-staging-tf"   # the operator permission set from phase 0.1
terraform -chdir=terraform/staging/bootstrap init      # no backend.tf yet -> local state
terraform -chdir=terraform/staging/bootstrap apply     # bucket + CMK + alias
Move-Item terraform/staging/bootstrap/backend.tf.example `
          terraform/staging/bootstrap/backend.tf
terraform -chdir=terraform/staging/bootstrap init -migrate-state   # -force-copy answers the prompt
aws s3 ls s3://<project>-tfstate-<account>-<region>/bootstrap/     # confirm the object EXISTS
Remove-Item terraform/staging/bootstrap/terraform.tfstate*         # only after that listing
```

Never `destroy` here. The bucket and the key carry `prevent_destroy`, and the bucket holds
every other root module's state.

**Address the CMK by its *alias* ARN in the backend block**, not its key ARN. The key's
UUID does not exist until this module has run, so a key ARN cannot be committed ahead of
time — but the alias name is fixed by the module. That single choice is what lets
`platform/backend.tf` and `env/backend.tf` be committed **complete**, instead of as
templates an operator edits between two applies. That edit is the most forgettable step in
the whole sequence. (Terraform 1.15.8 validates the value as a KMS key ARN and accepts an
alias ARN; a non-KMS ARN is rejected at `init` before any credential is read.)

**The key policy delegates to IAM (`:root`), never to named SSO role ARNs.** See
`02-landing-zone.md` — a named reserved-SSO ARN vanishes with its last permission-set
assignment and takes the state with it.

---

## Locking: native S3, no DynamoDB table

`use_lockfile = true` in every backend block. There is no lock table, and adding one is a
step backwards.

**The proof is not "the docs say so".** A foreign `.tflock` object in the state prefix
makes `plan` abort with **HTTP 412**. That is the acceptance check below, and it is worth
running once by hand so you recognise the error later.

---

## The rest of the guardrails, each with the failure it prevents

| Guardrail | Written as | The failure it prevents |
|---|---|---|
| Account pinning | `allowed_account_ids = [<id>]` on every provider block, in every root | A plan against the wrong account fails **before it reads anything**. Without it, a stale `AWS_PROFILE` plans against production |
| Tag enforcement | `default_tags` on every provider | The organisation tag policy only **reports** non-compliance unless it carries `enforced_for`. `default_tags` is therefore the actual enforcement — see `02-landing-zone.md` trap 3 |
| Provider pinning | `hashicorp/aws ~> 6.62`, `required_version = ">= 1.10, < 2.0"` | The Express service resource exists since 6.23 and its attribute shapes were verified against `terraform providers schema -json`. Verify shapes against the pinned version, never against blog posts |
| Lockfiles | commit `.terraform.lock.hcl`; never state, plans or `.terraform/` | — |
| Static CI | `fmt -check -recursive` **from the repo root** + `validate` per root, no credentials, no backend, no plan | `-chdir` on one root never covers `modules/`, so a local green and a red CI gate are both correct. And never pipe `fmt` — `terraform fmt \| head` swallows the exit code and reports success |

---

## Two registries, and the arithmetic behind the tags

**Two ECR repositories per account:**

- `<name>` — **IMMUTABLE**. A tag points at one digest forever.
- `<name>-buildcache` — **MUTABLE**. BuildKit rewrites the same cache tag on every build;
  against an immutable repository the second push fails. One cache tag per branch, with the
  default branch as fallback.

**Prefix-first image tags**, because **ECR lifecycle rules match on tag prefixes only**:
`staging-<sha>`, `staging-<sha>-migrate`, `staging-<sha>-dbtools`; later `prod-<sha>`; and
`pipeline-probe-<sha>` for this phase's probe, expiring after 7 days.

Now the arithmetic that catches everyone. One commit publishes **three** images under the
same prefix. So a rule that says "keep the last 20" keeps roughly **six commits** of
rollback depth — about a weekend. Staging can live with 20. Production is set to **60**,
which is twenty commits, and the storage cost of a manifest nobody pulls is the layers
only. **Raise the retention whenever you add an image variant**, in the same change.

---

## The trust: no key, no wildcard, no escalation

Two roles, both in `platform/`, both trusting the same OIDC provider.

**The publisher role** may push to exactly the two repositories and nothing else. Its trust
policy is two `StringEquals` conditions:

```hcl
condition {                       # aud
  test = "StringEquals"
  variable = "token.actions.githubusercontent.com:aud"
  values   = ["sts.amazonaws.com"]
}
condition {                       # sub — EXACT, no wildcard
  test = "StringEquals"
  variable = "token.actions.githubusercontent.com:sub"
  values   = ["repo:<org>/<repo>:environment:${var.github_environment}"]
}
```

`environment:*` and branch wildcards are deliberately not accepted. On top of the allow
statements sits an explicit **Deny** on `sts:AssumeRole`, `iam:*`, and every ECR call that
would reshape the registry (`SetRepositoryPolicy`, `PutLifecyclePolicy`,
`PutImageTagMutability`, `DeleteRepository`, `BatchDeleteImage`). The role publishes
images; it never gains new identities and never rewrites the rules it lives under.

Omit `thumbprint_list`. AWS validates GitHub's issuer against its own CA trust store and
only falls back to a thumbprint when that fails.

**The runtask role** (needed from phase 3, built here) is the one that removes the database
URL from CI entirely. It may register a revision of **named task families**, run them in
**one cluster**, watch them and read one log group:

```hcl
statement {
  sid       = "RunMigrateTask"
  actions   = ["ecs:RunTask"]
  resources = [for f in local.families : "${f}:*"]
  condition {
    test     = "ArnEquals"
    variable = "ecs:cluster"
    values   = [local.cluster]
  }
}
```

Two details that are easy to get wrong:

- **The ARNs are name *patterns*, computed from account, region and a name variable — not
  read out of the env state.** That is what lets you destroy and recreate `env/` without
  invalidating the trust. It is the same reason the role lives in `platform/`.
- **Network discovery is by tag**, granted as `ec2:DescribeSubnets` +
  `ec2:DescribeSecurityGroups`. The alternative — copying subnet and security-group ids into
  GitHub variables — drifts on the next env recreate, and the failure is a RunTask into a
  subnet that no longer exists.

`RegisterTaskDefinition` and `DescribeTaskDefinition` do not support resource-level ARNs,
so they are `*`; the family is enforced by the `RunTask` condition and by the `PassRole`
scope on the execution role (with `iam:PassedToService = ecs-tasks.amazonaws.com`).

### The casing trap — spend five minutes here, not an afternoon

The `sub` claim is an **exact** match including case. A repository environment named
`Production` while every workflow file writes `production` fails as
`Not authorized to perform sts:AssumeRoleWithWebIdentity`, and **nothing** in Terraform,
the workflow or IAM says which casing was expected.

Two mitigations, both cheap, both required:

1. Make the environment name a **variable** in the prod platform root, so it is corrected in
   one place.
2. **Print the required subject as an output:**
   `output "oidc_trust_subject" { value = "repo:<org>/<repo>:environment:${var.github_environment}" }`.
   Then have the workflow print the claim a real job presents (decode the `sub` from
   `core.getIDToken('sts.amazonaws.com')` — never the token itself). Compare the two strings
   **before** the first publish.

Settle it empirically: `gh api repos/<org>/<repo>/environments --jq '.environments[].name'`.
Here that returned `Preview, Production, staging` — the production environment really is
capitalised, and the workflow was the thing that was wrong.

This is rule 1 in miniature: the runbook lives in the state file.

---

## The acceptance criterion

This is the centrepiece of the phase. Four checks, all commands, and **none of them
involves your application**.

| # | Check | Pass condition |
|---|---|---|
| 1 | `terraform plan` in every root, **twice** | Empty both times. A second non-empty plan means something is not idempotent, and you will chase it for a week later |
| 2 | Start an `apply`, then start a second one in parallel | The second **blocks on the lockfile**. Verify the mechanism once by hand: a foreign `.tflock` object makes `plan` abort with **HTTP 412** |
| 3 | Trigger the publish workflow **with no repository secret configured at all** | `hello-world:$SHA` (here: `pipeline-probe-<sha>`, an `alpine:3.20` with a `CMD echo`) appears in ECR. The run's own `aws sts get-caller-identity` names the publisher role |
| 4 | `terraform destroy` on `env/` | `platform/` still stands: registry, OIDC provider and both roles survive. Re-plan `platform/` and it is empty |

Check 3 is the load-bearing one. **No database URL and no long-lived cloud key exists in
CI, ever** — the migration job assumes a role scoped to two task families in one cluster in
one account, the task reads the managed master secret from inside the VPC, and the runner
only ever sees task ids. That is a structural property of the layout, and this is the phase
that proves it. If it can only be proven once your application builds, it is not proven.

Check 4 is what makes the three-key split real rather than aspirational. Run it once, on
staging, deliberately.

---

## Traps

Symptom-first list in `gotchas.md` §B. Ordering constraints in `ordering.md` — the
bootstrap → platform → env chain and the `-target` trap both live there.

Two that will bite in this phase specifically:

- **`terraform apply` blocked by the agent's own tooling**, non-deterministically, and
  especially on database resources. Generate the plan, hand the file to the operator, let
  them execute. Do not route around it via other tools.
- **`InvalidGrantException` mid-apply** is the four-hour SSO session expiring.
  `aws sso login --profile <project>`. It is the reason — do not go looking for another one.

---

## What this phase does not establish

- **Nothing about your application.** By design. `hello-world` proves the trust, the
  registry, the lifecycle rules and the state layout. It proves nothing about whether your
  code builds in a container — that is phase 2, and it is 3–4 days, not an afternoon.
- **No network, no database, no cluster.** The runtask role is built here and points at
  cluster and family *names* that do not exist yet. That is intentional and it is why the
  ARNs are patterns — but it also means the role is untested until phase 3.
- **No apply-from-CI.** The validate workflow runs `fmt` and `validate` only, with no
  credentials and no backend. Plans and applies stay operator-run. If you want CI applies,
  that is a separate decision with its own blast radius, and this phase does not make it.
- **The tag policy still does not enforce anything.** `default_tags` covers what Terraform
  creates. Anything created outside Terraform — console, CLI, another tool — is still
  untagged and nothing blocks it.
- **The GitHub environment casing is not proven until a real job presents a token.** The
  Terraform output tells you what the role *requires*; only a run tells you what the
  repository *sends*.
