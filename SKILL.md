---
name: vercel-to-aws
description: "Move a containerisable web app (default: Next.js + Postgres) off Vercel onto AWS — ECS Express Mode, RDS, a shared cache, CloudFront, EventBridge Scheduler — in seven phases plus a landing zone, each closing on an executable gate. Use when the user says 'migrate off Vercel', 'move this to AWS', 'get us off Vercel', 'raus aus Vercel', 'auf AWS umziehen', or asks how to leave a PaaS for owned infrastructure. Covers the platform-coupling inventory, the architecture decision tree and its rejected alternatives, the landing zone, Terraform layout, containerisation, network and data, first rollout, platform adapters, the cutover with its rollback, and a 180-row trap catalogue. Ships an anonymised copy of a known-working Terraform tree, Dockerfile, workflows and operator scripts."
argument-hint: "[inventory | phase <n> | gate <name> | traps <category>]"
disable-model-invocation: false
user-invocable: true
---

# vercel-to-aws — leave the PaaS without taking production down

This skill reproduces a migration that actually happened: a Next.js + Postgres product
moved from Vercel to AWS `eu-central-1` between 2026-08-25 and 2026-08-30, in eight
numbered phases, with a zero-downtime DNS cutover.

What it carries is not the HCL. It is the **order**, the **gates**, and the **180 traps**
— every one of which was found by running into it. Fifteen defects in the cutover phase
alone, and *not one came from reading the code*. Several would have taken production
down silently: a freshly generated TOTP key locks every admin out behind mandatory 2FA;
an RLS probe's cleanup revokes the app role's login; a secret name listed before the
secret exists means tasks that never start, with an error that names nothing.

**Default assumption:** a containerisable Next.js app with a Postgres database. Row-level
security, a SaaS scheduler, Stripe, web push and 2FA appear as clearly-marked conditional
sections — apply them only when step 0 finds them.

---

## The five rules

Stated once, applied in every phase.

**1 · The runbook lives in the state file.** Nine of the twenty-eight outputs in the
source project's production env root are not values — they are instructions computed
from state: which secret names must exist and what breaks per missing one, the
preconditions for two tasks, the CDN smoke tests, the origin-lockdown commands, the
RunTask line for migrations, the DNS records to create. A runbook in a markdown file
drifts. One derived from the state that exists cannot. **Every operator step that depends
on infrastructure gets an output.**

**2 · Prove the pipe before the cargo.** Phase 1's deliverable is a `hello-world` image
in the registry, pushed by a CI run **with no repository secret at all**. Not your app.
If the pipeline's acceptance depends on the app building, a container problem and a trust
problem look identical, and you debug both at once.

**3 · Liveness and readiness are different endpoints and must never merge.** The liveness
route touches nothing — no database, no cache, no auth — because a liveness check that
depends on the database turns a database incident into a restart storm. The readiness
route probes the stateful dependencies and is what the load balancer checks, because a
task with a dead database must stop receiving traffic. **The second half of that argument
is latency**, and it is the part everyone skips: the managed target group runs on load
balancer defaults — 30 s interval, **5 s timeout**, 2 failures and the task is replaced —
so every probe needs an explicit budget and they must run concurrently. An unbounded
query waits the connection-pool timeout, typically 10 s, *twice* the health-check
timeout: a **slow** dependency, not a dead one, is enough to take healthy tasks out of
service. And a degraded shared cache must report 200, never 503, or the same storm
returns by another door.

**4 · Ask what the check cannot see, and say it in the check.** The DNS parity script
states its own blind spot in its header: it enumerates the *new* zone and proves every
record in it matches the old nameservers, but a record that exists at the old provider
and was never copied is invisible, *"because there is no way to enumerate a zone you do
not control."* The other half is the registrar's export, and both are required — *"a green
run of this script against an incomplete zone is a green run against an incomplete
zone."* The same discipline catches the `--no-acl` trap (a schema diff that silently drops
every GRANT and cannot see the security model) and the CROSSSLOT trap (the shared-store
question was asked of the rate limiter and never of the cache handler). Absence can be
evidence — but only if you write down why it is.

**5 · Name the criterion you cannot satisfy.** Do not reformulate it, and do not build
something to make the sentence true. One acceptance criterion turned out to have no
subject in the codebase; the honest response was to say so, refuse to add a page purely
to satisfy it, redirect the check at what the shared cache *actually* serves, prove the
provable parts, and state the rest as an open gap with the exact work that would close
it. **Every phase ends with what it did not establish.**

---

## Step 0 — inventory the platform coupling

**Order within this step:** copy `assets/MIGRATION-template.md` to
`docs/migration/MIGRATION.md` in the target repo *first*, then run the probes and write
the inventory **into it**. A ledger that starts after the inventory has already lost its
first entry.

Then do this before anything else. It is what makes phase 5 scopeable, and no amount of
AWS knowledge substitutes for it.

Grep the target repo and fill this table. Load `references/00-inventory.md` for the exact
probes.

| If this hits | Phase 5 owes you |
|---|---|
| `@vercel/blob`, `*.vercel-blob.com` | object storage plus a CDN path — **and** a copy-and-rewrite of rows already holding absolute provider URLs |
| `@vercel/kv`, `UPSTASH_REDIS_REST` | a shared store behind the same interface — then ask the multi-key question of **every** call site |
| `crons` in `vercel.json` / `vercel.ts` | a scheduler → one-off container runs |
| a SaaS scheduler you believe already took the crons | **verify it registers functions.** Here the `crons` array was deleted on that belief and the SaaS listed zero functions in every environment. Nothing ran the scheduled work for weeks |
| `waitUntil`, `@vercel/functions` | an explicit await or a queue — off-platform it is a **silent no-op** |
| `runtime = 'edge'`, `middleware.ts` | a runtime check — and the `webpackIgnore` trap (`gotchas.md` §C: `webpackIgnore` does **not** keep a module out of the edge bundle) |
| `x-forwarded-for` parsing | re-derive which entry is the client behind a CDN, and treat the CDN's own headers as untrusted until the origin is locked |
| `NEXT_PUBLIC_*` | one image per environment. A domain change is a **rebuild**, not a Terraform change |
| `export const revalidate`, `revalidateTag` | a shared cache handler — and a gate that proves it is actually shared |
| `next/image`, `images.domains` | `sharp` in the image, or a loader |
| `process.cwd()`, `public/uploads` writes | on Fargate this is broken three ways. Find every caller |
| managed Postgres (Vercel PG / Neon / Supabase) | the dump-restore path, the schema diff, and the extensions and roles the target will refuse |

**Output:** a written inventory the operator signs off. Do not start phase 0 without it.

---

## The artifact you maintain: `docs/migration/MIGRATION.md`

Write this into the **target** repo before phase 0, from
`assets/MIGRATION-template.md`. A migration runs for days across many sessions; without a
ledger every new session re-argues the database class, the task count and the DNS move.

Four sections, maintained throughout:

1. **The signed-off inventory** — the scope of phase 5, frozen.
2. **Decisions, numbered, with their consequence.** One sentence of decision, one of what
   it commits you to. New sessions read this instead of re-deriving it.
3. **Phase status with evidence.** Not "phase 3 ✅" but the output that closed it — the
   migration count, the probe's 4/4, the rollback that was *executed*.
4. **Open unknowns, and which phase owns each** — including the ones deliberately left
   open.

**Do not advance a phase whose evidence line is empty.**

---

## Step 1 — choose the architecture

Load `references/01-decision-tree.md`. Do not assume this project's answer; a different
app legitimately lands elsewhere. The page carries the reasoning for each choice *and the
condition that flips it*, plus the **couplings** — decisions that look independent and
are not. The sharpest one: "skip the shared cache to save $7/month" is not combinable
with putting a CDN in front, as long as the app takes the last `x-forwarded-for` entry.
Behind a CDN that entry is the edge IP, so every client of one edge shares a single
rate-limit bucket. A cost lever silently became a security regression.

Then load `references/01b-jobs-taxonomy.md` and classify the background jobs — a separate
decision, usually made too casually. Clock-anchored jobs map onto a scheduler one-for-one.
Event-anchored durable sleeps (started by a business event, sleeping for weeks,
revalidating on wake, cancellable, self-superseding) do not, unless the scheduler has
*named* one-off schedules. A plain delayed queue cannot express them — the usual maximum
delay is 15 minutes.

---

## The phases

Each carries five things: what it builds · the success criterion **as a command** ·
whether it is reversible · which reference to load · its traps by name.

| # | Name | Reversible? | The thing not to soften |
|---|---|---|---|
| 0 | Landing zone — `references/02-landing-zone.md` | account emails: **no** | SCPs do not cover the management account, and it must stay workload-free |
| 0.1 | Operator permission set — same file | yes | PowerUser cannot create an OIDC provider or an IAM role. Never apply as admin. And removing the last assignment of this permission set drops its ARN from the state bucket's key policy — **the state becomes unreadable**. *Defusal: delegate the key policy to IAM (`:root`) rather than naming SSO role ARNs, so no assignment change can lock the state; keep the landing zone's execution role as break-glass* |
| 1 | IaC + pipeline — `references/03-iac-foundation.md` | yes (`platform/` survives an `env/` destroy) | Proves the pipe, not the cargo |
| 2 | Containerisation — `references/04-containerize.md` | yes | **Its own phase, 3–4 days, the largest single item of the move.** Call it "groundwork" and you produce a phase that cannot be finished |
| 3 | Network + data — `references/05-network-and-data.md` | yes | No NAT gateway ⇒ every one-off task needs a public IP, or it cannot even pull its image |
| 4 | First rollout — `references/06-first-rollout.md` | yes — **the criterion is a rollback executed** | One task. The CAA analysis. Two load-balancer settings the IaC does not own, and neither survives an apply |
| 5 | Platform adapters — `references/07-platform-adapters.md` | yes | Two tasks only *after* the shared-store gate passes — for every store, not the one you thought of |
| 6 | Cutover — `references/08-cutover.md` | stage 1 yes; stage 2 **only until the old platform is off** | Acceptance runs *before* the old platform goes off. Nothing forces those to be one action |
| 7 | Leaving the SaaS scheduler | — | Explicitly **not** part of the migration |

**Before phase 3, read `references/ordering.md`.** Almost every expensive defect here was
an ordering error, and the constraints are not guessable.

> **Two numbering systems, deliberately.** The phases above are 0–7. Inside phase 6 the
> cutover has its own sub-packages **P0–P8**. They are unrelated — "P3" is a cutover
> sub-package, not phase 3. `08-cutover.md` uses the P-numbers throughout.

---

## The structural rules

- **Three Terraform state keys per account** — `bootstrap/`, `platform/`, `env/`. The
  split exists so a `destroy` of `env/` (the documented way to stop paying for an idle
  staging) cannot take the registry, the CI trust anchor or the immutable ECS
  infrastructure role with it.
- **Two image repositories** — app (immutable) and buildcache (mutable). BuildKit
  overwrites its cache tag; against an immutable repository the second push fails.
- **Prefix-first image tags** — `<env>-<sha>`, `-migrate`, `-dbtools`. Lifecycle rules
  match prefixes only, so one commit publishing three images makes "keep last 20" mean
  six commits of rollback depth.
- **Three deployable targets from one Dockerfile** — `runtime`; `migrate` (the ORM CLI is
  a devDependency, absent from the standalone output); `dbtools` (your own gate scripts
  plus a database client, because the database is reachable only from inside the VPC).
- **No database URL and no long-lived cloud key exists in CI, ever.** The migration job
  assumes an OIDC role scoped to exactly two task families in exactly one cluster in one
  account; the task reads the managed master secret inside the VPC; the runner only sees
  task ids. This is a structural property and it is phase 1's acceptance criterion.
- **The task count is a trajectory, not a setting.** Phase 4 runs **exactly one** task,
  because with one task a shared-store bug cannot fail and cannot be seen. It goes to
  **two** only after phase 5's capability probe is green — that one probe, which runs
  from the tools task family and needs no second task. The other two-task checks are
  confirmations *after* the raise, not preconditions for it. Production ends at two.
- **Production is not green-field.** Ask continuously: *what does the restored database
  point at that does not travel in the dump?*

---

## Known false alarms — red that is not your code

- A CI job red after 3–5 s with **no log**: read
  `gh api repos/:o/:r/check-runs/<id>/annotations`. Usually billing, not tests.
- `InvalidGrantException` mid-apply: the 4-hour SSO session expired. `aws sso login`.
- An **empty task log stream**: a stale task definition pinned a pruned image. The reason
  is only in `describe-tasks → stoppedReason`. Also, streams lag a few seconds after a
  task stops — ask again before concluding "no output".
- `aws logs` dying on `'charmap' codec can't encode`: PowerShell with
  `$env:PYTHONUTF8="1"`.
- `terraform fmt | head` reporting success: the pipe swallowed the exit code.
- fnm noise on stderr during a `cd`: noise, not a failure — but never `cd` in a chain;
  use `git -C`, `pnpm -C`, `terraform -chdir`.

---

## Bundled Resources

**Load before you start:**
- `references/00-inventory.md` — the grep probes and the sign-off artifact.
- `references/01-decision-tree.md` — **read before choosing any AWS service.** Every
  rejected alternative with the condition that makes it right, and the couplings.
- `references/01b-jobs-taxonomy.md` — before choosing a scheduler.

**Load at the phase:**
- `references/02-landing-zone.md` … `references/08-cutover.md` — one per phase.

**Load repeatedly:**
- `references/ordering.md` — **before phase 3 and again before the cutover.** The
  dependency list, the `-target` trap, and the reversibility table.
- `references/gotchas.md` — 180 rows, symptom-first, in six categories (A AWS platform · B Terraform · C container build & Next.js · D database & dump-restore · E application adapters · F operator tooling/CI/Windows), each classed
  `V`/`AWS`/`K`/`T`. **Grep it by symptom when something fails**, and skim the category
  for a phase before starting it.
- `references/verification-gates.md` — every gate as a command, its pass condition, and
  what it does **not** prove.
- `references/operator-blocks.md` — what only a human can do, batched per phase. Emit the
  block at the start of each phase rather than one item at a time across a day.

**Load when the question comes up:**
- `references/cost-and-sizing.md` — the fixed block is the lever, not compute.
- `references/adapting.md` — different stack, team, or starting point.

**Assets** — `assets/README.md` first; it carries the substitution table and says which
files are drop-ins and which are worked examples.
- `assets/MIGRATION-template.md` — the ledger. Copy it into the target repo at step 0.
- `assets/terraform/` — 12 modules + two accounts × {bootstrap, platform, env}, verbatim.
- `assets/docker/` — six-stage Dockerfile, `.dockerignore`, three entrypoints.
- `assets/workflows/` — publish (staging + production), migrate, terraform-validate.
- `assets/scripts/` — fourteen operator tools. **Read their file headers** — they carry the
  design rationale, not just the usage.
- `assets/app-adapters/` — object store, cache handler, both health routes, as worked
  examples rather than drop-ins.
- `assets/runbook-templates/` — the two source runbooks. Their *structure* is the point.

---

## Keeping this honest

This skill lives in `~/.claude/skills/`, which is **not version-controlled**. If it
matters to a team, copy it into a repo.

**The assets are anonymised**, by literal string substitution only — project name,
repository, account ids, hostnames, database roles, resource ids and the registrar's
records became `acme` / `example.com` / `111111111111` and friends. No logic, ordering,
comment or measured number was changed. `assets/README.md` lists exactly what was
substituted, and what was deliberately left alone because it is a public fact and
instructionally load-bearing. The proof the substitution is harmless is that all six
Terraform roots still `init -backend=false` + `validate` clean, and that `rename.ps1`
round-trips them to a new identity that also validates.

Its facts have dates, and `assets/README.md` carries them in one table. The load-bearing
one: App Runner entered maintenance mode on 2026-04-30, which is the only reason ECS
Express Mode is the default here. Anything marked *verify this is still true* should be
re-checked against the vendor docs before it drives a decision — and when it has drifted,
fix this skill rather than working around it.
