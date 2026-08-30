# vercel-to-aws

A playbook for moving a containerisable web app off Vercel onto AWS — written from one
migration that actually happened, in August 2026, over five days, with a zero-downtime DNS
cutover.

It ships as a [Claude Code](https://claude.com/claude-code) skill, but **most of it is
prose and infrastructure you can use without Claude**: sixteen reference documents, a
180-row trap catalogue, and a Terraform tree that was applied and served production
traffic.

---

## What is actually in here

| | |
|---|---|
| `SKILL.md` | the orchestrator — five rules, an inventory step, seven phases plus a landing zone |
| `references/` | 16 documents, ~3,900 lines. The phases, the ordering constraints, the gates, the traps |
| `assets/` | 105 files, ~14,000 lines. Terraform (12 modules × 2 accounts × 3 roots), a six-stage Dockerfile, CI workflows, 14 operator scripts |

The two pages worth reading even if you never run any of it:

- **[`references/gotchas.md`](references/gotchas.md)** — 180 traps, symptom first. Every
  one cost someone real time. Each is classed `V` (Vercel-specific) / `AWS` (generic) /
  `N` (Next.js) / `K` (source-project-specific) / `T` (tooling & CI), so you can skip
  whole blocks that cannot apply to you.
- **[`references/ordering.md`](references/ordering.md)** — the dependency list. Nearly
  every expensive defect in this migration was an *ordering* error, not a knowledge error,
  and the constraints are not guessable.

## The shape of the target

ECS Express Mode on Fargate · RDS PostgreSQL · ElastiCache Serverless · S3 + CloudFront ·
EventBridge Scheduler · Secrets Manager · GitHub OIDC, no long-lived keys · Terraform,
three state keys per account.

**Do not assume that is your answer.**
[`references/01-decision-tree.md`](references/01-decision-tree.md) carries every rejected
alternative — staying serverless, App Runner, EKS, Aurora Serverless v2, API Gateway, a
connection pooler, CI-provider cron — *with the condition that flips each one*. A
different app legitimately lands somewhere else, and the reasoning is what tells you which
case you are in.

## Five things it insists on

1. **The runbook lives in the state file.** Nine Terraform outputs are not values, they
   are instructions computed from state. A markdown runbook drifts; one derived from what
   exists cannot.
2. **Prove the pipe before the cargo.** The CI phase's deliverable is a `hello-world`
   image pushed with *no repository secret configured at all* — not your app. Otherwise a
   container problem and a trust problem look identical.
3. **Liveness and readiness are different endpoints and must never merge** — including the
   latency half, which everyone skips: an unbounded probe waits the connection-pool
   timeout, twice the health-check timeout, so a *slow* dependency takes healthy tasks out
   of service.
4. **Every check declares what it cannot see.** A green run of an incomplete check is a
   green run of an incomplete check.
5. **Name the criterion you cannot satisfy** — do not reformulate it, and do not build
   something to make the sentence true.

## Using it with Claude Code

```bash
git clone https://github.com/MightyMischa/vercel-to-aws
cp -r vercel-to-aws ~/.claude/skills/
```

Then `/vercel-to-aws`, or just describe the task — "we want to get this Next.js app off
Vercel onto AWS". It starts by inventorying what your app takes from the platform, because
that is what scopes the adapter work, and no amount of AWS knowledge substitutes for it.

## Using the Terraform without Claude

Read [`assets/README.md`](assets/README.md) first. It says which files are drop-ins and
which are worked examples, and carries the substitution table plus `rename.ps1` (dry-run
by default).

After renaming, verify — a substitution over 7,000 lines of HCL is exactly the kind of
edit that looks right and is not:

```bash
terraform fmt -check -recursive <dir>     # do not pipe this; a pipe eats the exit code
# then in each of the six roots:
terraform init -backend=false && terraform validate
```

## Honesty about what this is

**The assets are anonymised** by literal string substitution — project name, repository,
account ids, hostnames, database roles, resource ids and DNS records became `acme` /
`example.com` / `111111111111`. No logic, ordering, comment or measured number was
changed. `assets/README.md` lists exactly what was substituted and what was deliberately
left alone.

**The numbers are one project's measurements**, not forecasts. Prices are from Frankfurt,
on-demand, August 2026 and will have moved. Facts marked *verify this is still true* are
load-bearing and perishable — the sharpest being that App Runner entered maintenance mode
on 2026-04-30, which is the only reason ECS Express Mode is the default here.

**It is opinionated about a small team.** One person, Windows, no platform engineers. Read
[`references/adapting.md`](references/adapting.md) for what changes when that is not you —
already on AWS, not Next.js, no ORM migrations, a monorepo, a team, or coming from Heroku
or Render instead.

**Some of it is deliberately unfinished, and says so.** There is no production migration
workflow (those ran by hand). The durable-sleep background jobs were left on their existing
scheduler on purpose, because migrating a running workflow engine mid-platform-change is a
separate project. Every phase ends with a section listing what it did *not* establish.

## Licence

MIT — see [LICENSE](LICENSE). Take the Terraform into a commercial project; that is what
shipping it is for.
