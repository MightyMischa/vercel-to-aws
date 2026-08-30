# 05 — network and data (phase 3)

What this phase builds: a VPC, a managed Postgres instance nothing outside the VPC can
reach, two one-off task families that can talk to it, the migrations applied, and the
least-privilege application role created. No web service yet — that is phase 4.

Read `references/ordering.md` first. Every constraint in its "Build and infrastructure"
table lands in this phase, and the `-target` trap is here rather than anywhere else.

---

## The network, and the one decision that shapes everything else

Two availability zones, a public and a private subnet in each, an internet gateway, and
**no NAT gateway**.

| Choice | Why | What it costs you |
|---|---|---|
| Tasks in the **public** subnets, one public IPv4 each | The app needs egress to the model API, the payment provider, the mail provider and the error tracker. ~3.6 $/month per address | Every task carries a routable address |
| No NAT gateway | ~35 $/month before the first byte, for egress the public subnets already give you | **Every one-off task must pass `assignPublicIp=ENABLED` or it cannot pull its image** |
| Database in the **private** subnets, local routes only | It has no reason to reach the internet | Nothing outside the VPC can reach it — including you, your CI runner and every gate script |

That last row is the phase's governing fact. It is why the gates run as containers, why
the schema diff in phase 6 is deliberately moved off this path, and why a `psql` from a
laptop is never the answer.

The `assignPublicIp` consequence does not announce itself. A task without a public address
in a subnet with no NAT route sits in `PENDING` for about two minutes and then `STOPPED`,
with an empty log stream. The reason lives only in `describe-tasks → stoppedReason`.

### Security groups: membership, not address ranges

Two groups, and the asymmetry is the point.

- **app** — the identity of every task (web service, migrate, dbtools, cron). It carries
  **no ingress rule of its own**. The managed load balancer's own group handles
  balancer→task; a RunTask needs none. Its whole job is to be the only source the database
  accepts.
- **db** — accepts `5432` from the app group by reference. No CIDR. "Who can reach the
  database" becomes a membership question, which is auditable, instead of an address-range
  question, which is not.

Add a cache later and it takes the same shape: `6379` from the app group only, no egress
rule at all, because a cache initiates nothing.

The app group having no ingress has a consequence worth writing into the ledger now: **you
cannot address an individual task.** The load balancer is the only way in. Phase 5's
two-task verification runs into this, and it is why one gap there stays open.

---

## The database

| Setting | Take this | Because |
|---|---|---|
| Engine major version | The **newest** the provider offers | A new setup has no reason to inherit a major upgrade. This project took 17 |
| Master password | **Managed by the provider, rotated on a schedule** (7 days here) | It never enters Terraform state and never enters CI. Nothing to leak, nothing to rotate by hand |
| Master username | Whatever your existing migrations already assume | Hand-applied history that does `SET LOCAL ROLE postgres` is a no-op if the master is named `postgres`, and a `role does not exist` if it is not |
| `rds.force_ssl = 1` | Explicit, with `apply_method = "pending-reboot"` | It is a **static** parameter. Without the explicit method every later plan proposes the same no-op change forever |
| Backup window | **Before** the daily job window | `02:00-03:00` UTC against a `03:00` cron. A backup overlapping the heaviest job of the day is a self-inflicted latency incident |
| `final_snapshot_identifier` | Named explicitly whenever `skip_final_snapshot` is false | A deliberate, deprotected delete still leaves `<project>-<env>-final` |
| `apply_immediately` | `true` on staging, **`false` on production** | A production modification is a maintenance action. Pass `-var db_apply_immediately=true` per change instead |
| `deletion_protection` | `false` on staging, **`true` on production** | Staging's `terraform destroy` on `env/` is the documented cost lever. Production has no such lever |
| PITR retention | 7 days staging, **35 days production** | The recoverable event is a bad migration noticed late, not a lost instance |
| Org backup vault | Off staging, **on production** | Vault copies survive a deleted instance and a compromised account. PITR does not |

Take the two "why" columns for `apply_immediately` and `deletion_protection` seriously:
they are the only two settings where staging and production must differ *and* where a
careless `-var` override silently undoes the difference. Print them from a
`db_durability` output so a reader can confirm them without opening the module.

---

## Two one-off task families, and why they are not one

| Family | Image | Carries | Runs |
|---|---|---|---|
| `<project>-migrate-<env>` | lean | the ORM CLI only | on every deploy |
| `<project>-dbtools-<env>` | full dependency tree + a database client | your `scripts/`, the gates, the probes, the restore | by hand, at gates |

The split is not tidiness. The migrate image runs on every deploy and should be small and
boring; the dbtools image exists because **the database is reachable only from inside the
VPC**, so every gate, probe, dump-replay and role-creation script you own has to become a
container that runs in it. Merging them means every deploy ships your whole tool tree.

Both take `PGHOST` / `PGPORT` / `PGDATABASE` as plain environment and `PGUSER` /
`PGPASSWORD` as two separate keys of the managed master secret. **The entrypoint assembles
the connection URL at container start.** That one line is what makes a password rotation a
non-event: a composed connection-string secret goes stale the first time the provider
rotates, and it goes stale silently, at 03:00, in a job nobody is watching.

### The RunTask shape you will type twenty times

```bash
NET='awsvpcConfiguration={subnets=[<public-a>,<public-b>],securityGroups=[<app-sg>],assignPublicIp=ENABLED}'

aws ecs run-task --cluster <project>-<env> --launch-type FARGATE \
  --task-definition <project>-dbtools-<env> --network-configuration "$NET" \
  --overrides '{"containerOverrides":[{"name":"dbtools","command":["node","scripts/check-rls-coverage.js"]}]}'
```

Two habits to build now:

- **Address the Terraform-owned revision explicitly** (`family:<revision>`). `run-task`
  without one takes the newest ACTIVE revision, and hand-registered revisions outrank
  Terraform's. That is how one dbtools family went stale, pinned a pruned image, and
  failed as two minutes of `PENDING` and an empty log stream. See `gotchas.md` §A.
- **On Windows, set `$env:PYTHONUTF8="1"` before reading logs.** The CLI aborts with
  `'charmap' codec can't encode` the moment a log line contains a box-drawing character.
  And a stream is still empty for a few seconds after the task stops — ask again before
  concluding the task printed nothing.

---

## The migration workflow, and its structural property

The migration job is not "CI with a database URL". Build it so that the sentence *"no
database URL and no long-lived cloud key exists in CI"* is true by construction:

1. **No database URL exists anywhere in CI.** The task reads the managed master secret
   inside the VPC. The runner only ever sees task ids.
2. **The role the job assumes may run exactly two task families, in exactly one cluster,
   in one account.** There is no production role, cluster or account it could be pointed
   at by editing a variable.
3. **The trust policy is pinned to one repository environment.** Not the repository — the
   environment.

Then the job itself: assume the role, verify the image tag already exists in the registry
(**the workflow never builds**), re-register the Terraform-owned task definition with this
commit's image, RunTask, wait, read the log, and assert on its content rather than on the
exit code:

```bash
expected=$(find prisma/migrations -mindepth 1 -maxdepth 1 -type d | wc -l)
grep -q "${expected} migrations found" task-deploy.log
# then a second task: migrate status
grep -q "Database schema is up to date" status.log
```

A second task running `migrate status` is what lets the workflow end on a sentence rather
than on a hopeful zero.

**Discover the network by tag, never by hard-coded id.** The workflow filters subnets on
`tag:Name = <project>-<env>-public-*` plus `tag:Project`, and the security group on
`group-name = <project>-app-<env>`. Ids drift; a destroyed-and-reapplied `env/` produces
new ones, and a workflow holding the old ones fails with `InvalidSubnetID.NotFound` days
later. Fail loudly when the lookup comes back empty:
`::error::<env> network not found — has terraform/<env>/env been applied?`

Ship it as `workflow_dispatch` only. Enable the push trigger after two green runs.

---

## Acceptance

Every row here closes on an **observation**, and none of them is "it applied cleanly".

The runnable commands live in `verification-gates.md` — this table is the pass conditions,
which is what you check them against. Three of them are the "kill switch" (the
RLS master-disable flag the policies read; it must be **off**), the **exempt list** (tables
deliberately outside RLS), and `<N>` (the count of directories under your migrations
folder). The cross-tenant probe runs **last** of the four; `ordering.md` says why.

| Gate | Pass condition |
|---|---|
| Migrations via one-off task | `<N> migrations found` where `<N>` is the directory count, then `Database schema is up to date!` |
| Tenancy / RLS coverage *(only if your project has RLS)* | every public table either has RLS or stands on an explicit exempt list |
| App-role grants *(same condition)* | the app role has DML everywhere it needs it, SELECT-only on global reference tables |
| Migration preflight | ledger, drift, DDL privilege, RLS posture, kill-switch state — all clear |
| Cross-tenant probe | 4/4: own row visible, foreign row **0 rows**, no other tenant id reachable, foreign write refused with `42501 new row violates row-level security policy` |
| **PITR restore rehearsed** | the restored instance reports **identical** counts to the source |
| Schema diff | a committed artefact, one sentence of judgement per statement |

The first run of this project's gates: 121 migrations, 109 tables with RLS, 55 exempt,
kill switch off, probe 4/4, and a 20-statement schema drift against the datamodel — all
additive from the database side.

### Rehearse the restore, do not assume it

Measured: **about 11 minutes from API call to `available`.** The restore creates a NEW
instance and never touches the source.

```bash
aws rds restore-db-instance-to-point-in-time \
  --source-db-instance-identifier <project>-<env> \
  --target-db-instance-identifier <project>-<env>-pitr-drill \
  --use-latest-restorable-time \
  --db-subnet-group-name <project>-<env> \
  --vpc-security-group-ids <db-sg-id> \
  --db-parameter-group-name <project>-<env>-postgres<major> \
  --db-instance-class db.t4g.micro --no-publicly-accessible --no-multi-az \
  --tags Key=Environment,Value=<env> Key=Project,Value=<project> Key=Owner,Value=<owner>
```

**The explicit-flags trap:** subnet group, security group and parameter group have to be
passed. Without them the restore lands in the default VPC — which does not exist in a
landing-zone account — or comes up **without `rds.force_ssl`**, which is a database that
works and is wrong.

Verify it the way you verify anything else: register a task definition whose `PGHOST`
points at the new endpoint and run the preflight gate. Pass condition is **identity with
the source**, not "it came up". This drill reported the same 121 migrations, the same 109
RLS tables and the same kill-switch state.

Then delete it — `--skip-final-snapshot --delete-automated-backups` — or it keeps
costing. **A real recovery differs in exactly one step:** do not delete it. Repoint the
application, or rename the two instances, which is faster and keeps the endpoint stable
for everything that hardcodes it.

---

## Turning the environment off — the cost lever, and what survives

`terraform destroy` on `<env>/env` removes the network, the database and the tasks. It
leaves `<env>/platform` untouched: registry, CI trust anchor and the immutable ECS
infrastructure roles survive, so the next `apply` does not rebuild the pipeline. **The
database goes with it** — which is acceptable only because a non-production environment
carries seed and synthetic data, and is the reason production data never leaves the
production account.

This lever is why `prevent_destroy` is not set anywhere: it accepts only a literal, so
making it true for production would make it true here too. Production's protection is
`deletion_protection` on the database, and `ordering.md` states precisely what that does
and does not buy you.

---

## What this phase does not establish

- **That the application runs.** Nothing has served a request. A green migration says the
  schema is right, not that the image boots, resolves its secrets, or answers.
- **That the app role's credential works from a task.** It exists in the database; phase 4
  is the first thing that authenticates with it.
- **That the restore path works for *your* data.** The PITR drill proves the provider's
  mechanism. A dump-and-replay of a foreign database is phase 6, and it fails differently.
- **Anything about the shared cache, uploads, schedulers or the CDN.** Those are phase 5,
  and inventing them here produces a phase that cannot be finished.
- **That the schema diff is clean.** The gate is that the diff was *taken and judged*, not
  that it was empty. A dirty diff is a finding; it costs a day and it is better spent here
  than during a cutover window.
