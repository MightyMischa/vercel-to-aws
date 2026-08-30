# Migration: <project> — <old platform> → AWS

> Copy this to `docs/migration/MIGRATION.md` in the **target** repo, commit it, and keep
> it current. It is the ledger: a migration runs for days across many sessions, and
> without this every new session re-argues the database class, the task count and the DNS
> move.
>
> **Do not advance a phase whose evidence line is empty.**

**Started:** <date> · **Target region:** <region> · **Owner:** <name>
**Status:** phase <n> — <one line>

---

## 1 · Inventory (signed off <date> by <name>)

Frozen at sign-off. Anything found later is a new numbered decision below, not a silent
widening of phase 5.

| Coupling | Present? | Phase 5 owes | Notes |
|---|---|---|---|
| Blob / object storage | | | rows holding absolute provider URLs do **not** travel in a dump |
| KV / Redis | | | |
| Platform crons | | | count, and note which are dispatchers |
| A SaaS scheduler | | | **verified it registers functions? (dashboard, per environment)** |
| `waitUntil` | | | silent no-op off-platform; N call sites |
| Edge runtime / middleware | | | |
| XFF parsing | | | |
| Build-time public config | | | list every name; each becomes a build arg |
| ISR / tag revalidation | | | |
| Image optimisation | | | |
| Local filesystem writes | | | |
| Managed Postgres | | | engine major, source and target |
| Non-standard extensions / roles | | | the target will refuse some |
| Preview environments | | | a decision, not a silent loss |

**Secrets, sorted:**

| Name | Generatable or carry-over? | If wrong |
|---|---|---|
| | | |

> Carry-over means something already in the database, in an authenticator app, in a
> browser, or in another deployment depends on this exact value. The two that cannot be
> guarded in code: a 2FA encryption key (no previous-key fallback) and a push keypair
> (internally consistent, silently orphans every subscription).

**Rows pointing at the old platform's storage:** <count> — measured, not assumed.

---

## 2 · Decisions

One sentence of decision, one of what it commits you to. New sessions read this instead
of re-deriving it. Never delete a row; supersede it with a new number.

| # | Date | Decision | Consequence |
|---|---|---|---|
| D1 | | Compute: <choice> | |
| D2 | | Database: <class>, <AZ config> | |
| D3 | | One image per environment; public config as build args | a domain change is a **rebuild**, not an apply |
| D4 | | Durable-sleep jobs stay on <incumbent> until after the cutover | that risk can fail in isolation |
| D5 | | Schema diff runs locally, in week 1 | takes the one genuine unknown off the critical path |
| D6 | | The old platform is switched off <when> | **this defines what stage-2 rollback is** — see §5 |
| D7 | | DNS: <zone move / A-record path / sibling name> | |

---

## 3 · Phase status

Evidence is the output that closed the phase, not a tick. If the evidence column is
empty, the phase is not done.

| Phase | Status | Evidence | Date |
|---|---|---|---|
| 0 · Landing zone | | `sts get-caller-identity` → AssumedRole not `:root`; N accounts Enrolled, 0 drift | |
| 0.1 · Operator permission set | | an apply creating an IAM role succeeded **without** admin | |
| 1 · IaC + pipeline | | plan twice empty · parallel apply blocked on the lockfile · a CI run **with no repository secret** pushed `hello-world:<sha>` · `destroy env/` left `platform/` standing | |
| 2 · Containerisation | | liveness 200 with no database · all N migrations against a throwaway Postgres in the same job · `docker history` has no `.env` · image sizes | |
| 3 · Network + data | | N migrations applied via one-off task · `migrate status` up to date · tenant probe 4/4 · **PITR restore rehearsed**, identical preflight · daily-run duration measured: <n>s | |
| 4 · First rollout | | health 200 with db ok · login + one mutating route · **rollback executed** (previous tag applied, health stayed 200, forward again) · idle timeout <n>s · both hostnames in **one** listener rule | |
| 5 · Platform adapters | | capability probe green (4 values) · cluster-mode banner grep **empty** · first refusal at request <n> (shared, not `limit × tasks`) · two task ids, same namespace · CDN behaviours verified | |
| 6 · Cutover | | schema diff judged · dump gate (N `COPY` blocks, no DDL, no `\restrict`) · restore row counts · 4 gates, probe **last** · pre-traffic gate 200 · acceptance · origin lockdown times out | |
| 7 · SaaS scheduler | not part of this migration | | |

---

## 4 · Open unknowns

Including the ones deliberately left open. An unknown with no owning phase is a risk
nobody is carrying.

| # | Unknown | Owning phase | Deliberate? |
|---|---|---|---|
| U1 | | | |

---

## 5 · Rollback, written before it is needed

Fill this in **before** the cutover, not during it.

| Point | Reversible? | The undo |
|---|---|---|
| Phases 0–5 | yes | `terraform destroy` on `env/`; `platform/` survives |
| Account emails, home region | **no** | — |
| Nameserver delegation | practically **no** | up to 48 h each way; treat as one-way |
| Stage 1 (data restore) | yes, at zero cost | the old database is untouched and still serving |
| Stage 2 (DNS), **before** the old platform is off | yes | point the record back |
| Stage 2, **after** the old platform is off | **no, not cleanly** | redeploy the old project · restore its environment · point DNS back · **reconcile every write that landed in the new database — no tooling, no reverse sync** |

**Therefore: acceptance and switching the old platform off are two separate actions.**
Nothing forces them to be one.

Acceptance, run before the switch-off:

```
curl -s https://<host>/api/health     # status ok, db ok, shared store ok, N task ids
# a login that succeeds
# one mutating route that writes and reads back
# a direct request to the load balancer's own hostname must TIME OUT
```

---

## 6 · Operator log

Who did which human-only step, and when. The failure mode is two people each assuming the
other took the DNS step.

| Date | Step | Who |
|---|---|---|
| | | |
