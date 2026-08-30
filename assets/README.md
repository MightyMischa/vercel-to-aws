# assets/ — a known-working tree, anonymised

Everything here is infrastructure that was applied, ran, and carried production traffic
for a real product. It was copied byte-for-byte and then **anonymised by literal string
substitution only** — no logic, structure, ordering or comment was rewritten to look
generic, because a tidied-up tree that has never been applied is worth less than a real
one you rename.

105 files, ~14,090 lines. What changed from the original, and nothing else:

| Category | Now reads |
|---|---|
| Project name | `acme` / `Acme` / `ACME` |
| Repository | `acme-org/acme-app` |
| AWS account ids | `111111111111` (prod), `222222222222` (staging), `333333333333` (management) |
| Hostnames | `example.com`, `app.example.com`, `app-staging.example.com` |
| Database roles | `acme_app`, `acme_migrator`, `acme_readonly` |
| VPC / subnet / security-group ids | `vpc-0aaa…`, `subnet-0aaa…`, `subnet-0bbb…`, `sg-0aaa…` |
| Database and CDN endpoints | placeholder hostnames of the same shape |
| The legacy host's address | `203.0.113.10` (RFC 5737 TEST-NET-3) |
| Registrar nameservers, mail host, DKIM selector, DMARC addresses | `*.registrar.example`, `sel1._domainkey`, `dmarc-*@example.com` |
| `Owner` tag | `platform-team` |

**Deliberately not anonymised**, because they are public facts and instructionally
load-bearing: `eu-central-1` and `us-east-1`; Vercel's documented public anycast
addresses in the A-record cutover path; the provider and Terraform version pins; every
measured number, error string and timing.

**The proof that the substitution did not break anything** is that all six Terraform
roots still pass `terraform init -backend=false` + `terraform validate`, and
`terraform fmt -check -recursive` is clean. Re-run those after your own rename; they are
a better guarantee for you than a hash against a repository you cannot see.

| Directory | Files | Lines | Drop-in? |
|---|---|---|---|
| `terraform/` | 74 | 7,322 | **modules yes, roots as examples** |
| `scripts/` | 14 | 2,560 | mostly — read the header of each |
| `docker/` | 5 | 384 | yes, after renaming one file |
| `workflows/` | 4 | 937 | yes |
| `app-adapters/` | 4 | 1,253 | **worked examples, not drop-ins** |
| `runbook-templates/` | 4 | 1,634 | examples — the *structure* is the point |

---

## What is a drop-in and what is not

**Drop-in after renaming** — `terraform/modules/**`, `docker/`, `workflows/`,
`terraform/probe/`. These are parameterised and were designed to be reused.

**Structural templates, expect to edit** — `terraform/{staging,prod}/{bootstrap,platform,env}`.
The roots encode one project's decisions: which modules, in which order, with which
values. `prod/env/main.tf` in particular is 698 lines of judgement calls. Read it, take
the shape, replace the substance. `prod/README.md` documents every place prod
deliberately differs from staging — that table is the most useful thing in the directory.

**Read, do not copy** — `app-adapters/`. Four files that show *how* a problem was solved,
against one codebase's interfaces:

| File | Read it for |
|---|---|
| `object-store.ts` | why stored URLs stay **relative**, and why every key carries a timestamp **and** a uuid |
| `cache-handler.js` | the multi-key call that answers CROSSSLOT on a cluster-mode cache — line ~558 is the whole lesson |
| `health-readiness-route.ts` | the probe-budget argument, in the docblock. The single most transferable file here |
| `health-liveness-route.ts` | how little a liveness route should touch |

**Not here at all**, because they are too project-shaped to copy safely: the rate-limit
store (889 lines, 36 named limiters) and the RLS coverage scripts. Their *contracts* are
in `references/07-platform-adapters.md`.

---

## The substitution table

Copy the tree, then run `rename.ps1` (see below) or do it by hand. These are the strings
that carry project identity:

| Find | Replace with | Notes |
|---|---|---|
| `acme` | your project slug | lowercase, appears in resource names, log groups, secret paths, image tags, database roles |
| `ACME`, `Acme` | your project name | comments and descriptions |
| `acme-org/acme-app` | `<owner>/<repo>` | **the OIDC trust matches this exactly** |
| `111111111111` | your production account id | |
| `222222222222` | your staging account id | |
| `333333333333` | your management account id | |
| `eu-central-1` | your home region | leave `us-east-1` alone — the CDN certificate must live there |
| `app.example.com` | your production hostname | also baked into the production build args |
| `app-staging.example.com` | your staging hostname | |
| `example.com` | your apex | |
| `acme_app` | your least-privilege database role | |
| `acme_migrator`, `acme_readonly` | your other roles | |
| `10.20.0.0/16`, `10.40.0.0/16` | your CIDRs | **choose different ones per environment** — identical CIDRs can never be peered, and it is only decidable at creation |
| `platform-team` | the `Owner` tag value | |

Values that are **not** substitutions and must be reconsidered rather than renamed:
`task_count`, the instance class, retention days, cache ceilings, the cron expressions,
and `optional_secret_names` (which must start empty — see below).

---

## Six things that will bite on first use

1. **`dockerignore.txt` must be renamed to `.dockerignore`** at your repo root. It is
   stored under a safe name here so that copying the directory somewhere cannot silently
   change a build. It is also the file that keeps an untracked `.env` out of your image,
   which was the only genuine security finding of the original review — do it first.

2. **`optional_secret_names` must be empty until the secrets exist.** ECS resolves every
   entry in a container's `secrets` list before the container starts. A name with no
   secret behind it is not an unset variable — it is a task that never starts, with an
   error that names nothing.

3. **`prod/env/secrets.auto.tfvars` is not in this tree, and never was in git.** It pins
   the origin-verify secret and the custom-domain flags, and Terraform auto-loads it. A
   fresh clone that applies without recreating it stops the CDN sending the origin header
   while the load-balancer rule still demands it — **every request 404s**. Recreate it
   before your first apply, and say so in your own README.

4. **There is no production migration workflow here.** `workflows/` has the staging one;
   production migrations were run by hand as one-off tasks. Building the production
   sibling is a small job — same shape, production environment, production role, the
   production cluster — but note that a required-reviewers approval gate is unavailable
   on a private repository without an enterprise plan, which is why it stayed manual.

5. **The GitHub environment name is matched exactly** by the OIDC trust `sub` claim.
   `Production` is not `production`. Print the required subject from the platform root's
   output and compare it against what a real job presents, *before* the first publish.

6. **The provider is pinned** (`hashicorp/aws ~> 6.62`, Terraform `>= 1.10, < 2.0`), and
   the `.terraform.lock.hcl` files are included on purpose — they pin what these
   configurations were verified against. Bump deliberately, not by drift.

---

## rename.ps1

```powershell
# Dry run first — this is the default.
.\rename.ps1 -Path C:\path\to\your\repo\terraform -Slug myproject `
             -Repo myorg/myrepo -ProdAccount 111111111111 -StagingAccount 222222222222

# Then apply.
.\rename.ps1 -Path ... -Slug ... -Apply
```

It refuses to run in place on this skill's own `assets/` directory. Review the dry-run
output — a substitution over 7,000 lines of HCL is exactly the kind of edit that looks
right and is not.

**After renaming, before anything else:**

```powershell
terraform fmt -check -recursive <your-terraform-dir>   # never pipe this; a pipe eats the exit code
# then, in each root:
terraform init -backend=false ; terraform validate
```

No credentials needed, no apply. If those pass in all six roots, the substitution did not
break the tree.

---

## The scripts

Fourteen operator tools. **Read the file header of each before running it** — they carry
the design rationale, and several state their own blind spots, which is the point.

| Script | What it is for |
|---|---|
| `create-app-secrets.mjs` | generate the random secrets — and **refuse** the carry-over names |
| `upload-app-secrets.mjs` | upload third-party keys from a file, never printing a value |
| `bootstrap-app-role.mjs` | create the least-privilege database role, from inside the VPC |
| `restore-dump.mjs` | replay a data dump; the header explains the two session settings that make it possible |
| `schema-drift-report.mjs` | the cutover's one genuine unknown, answerable in week 1 |
| `rls-cross-tenant-probe.mjs` | tenant isolation — **runs last of the gates**; the header says why |
| `run-cron-job.mjs` | the scheduler's task entrypoint; prints the literal token the alarm matches |
| `dns-inventory.mjs` · `gen-dns-tfvars.mjs` · `dns-parity-check.mjs` | the zone migration, in that order. The parity check states the half it cannot prove |
| `migrate-blob-uploads.mjs` | move files the database points at but a dump does not carry |
| `verify-provider-keys.mjs` · `verify-totp-key.mjs` · `verify-vapid-pair.mjs` | prove a carried-over secret is the right one **before** the cutover, read-only |

---

## Provenance

Extracted 2026-08-30 from a private repository, at the commit carrying the completed
production cutover, and anonymised as described at the top of this file. The source
project is a Next.js + PostgreSQL product that ran on Vercel from 2024 and moved to AWS
`eu-central-1` over five days in August 2026.

The infrastructure is real: it was applied, it served production traffic, and every
measured number in `references/` came off it. It is not a reference architecture written
to be published.

Line endings are LF throughout.

**Dated facts carried by these files**, each of which should be re-checked before it
drives a decision:

| Fact | As of | Where it matters |
|---|---|---|
| App Runner in maintenance mode since 2026-04-30 | 2026-08 | the entire compute choice |
| `hashicorp/aws ~> 6.62`, Terraform `>= 1.10, < 2.0` | 2026-08-26 | resource shapes; `.terraform.lock.hcl` pins it |
| Express Mode resource available since provider 6.23 | 2026-08 | `modules/ecs-express-service` |
| Prices (Frankfurt, on-demand, x86) | 2026-08-26 | `references/cost-and-sizing.md` |
| Corepack no longer shipped from Node 25 | 2026-08 | `docker/Dockerfile` base pin |
| Required reviewers unavailable on a private repo without an enterprise plan | 2026-08 | why there is no production migration workflow |
| CDN distribution comment ≤ 128 chars; DNS change-batch comment ≤ 256 | 2026-08 | invisible to `plan` and `validate` |
