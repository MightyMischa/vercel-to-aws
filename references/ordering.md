# ordering.md — every "X before Y", and what breaks otherwise

Almost every expensive defect in this migration was an **ordering error, not a knowledge
error**. The individual steps were all understood. What was not obvious was that some of
them are edges in a dependency graph and some are not, and the ones that are not look
identical until they fail.

Read this page before phase 3. Re-read it before the cutover.

---

## First: once, or twice?

Nothing else in this skill says it outright, so it is said here. The assets carry **two
account roots** (`staging/` and `prod/`), one gate in `verification-gates.md` is marked
*staging only*, and phase 6's own sub-packages open with "finish the non-production
environment" and then rebuild `bootstrap` → `platform` → `env` for production. That is two
environments, not one linear chain.

- **Phases 1–5 run in a non-production environment first, and are then repeated for
  production.** Same order, same gates, different account.
- **Phase 6 is production-only.** Its P0 closes out the non-production environment; P2–P5
  are the production repetition of phases 1–5, compressed into the cutover; P6–P8 are the
  data move and the flip, and those exist exactly once.
- **Phases 0 and 0.1 are the organisation, not an environment.** Once, for both accounts.

This qualifies the first row of the reversibility table below, and the qualification
matters. "Anything in phases 0–5 is reversible" is a statement about the **non-production
pass**, where `terraform destroy` on `env/` is a documented cost lever. On the production
pass the same phases run against the account that will hold real data, and from the
restore onwards the answer comes off the cutover rows instead. Do not read row 1 as
permission to destroy a production `env/`.

---

## The dependency list

Written as a numbered list, not drawn. An ASCII graph of this rots the moment a constraint
is added — and the two constraints operators most often miss (the cluster, and the
execution role's read on the master secret) are exactly the ones an arrow diagram tends to
leave out, because neither is an edge from anything. Every line here is also a row in one
of the tables that follow.

**Across the phases**

1. Phase 0 (landing zone) and 0.1 (operator permission set) before anything else.
2. The operator permission set is assigned **permanently** before anything touches state.
3. Per account: `bootstrap` → `platform` → `env`. Three state keys, in that order.
4. Phase 2 (containerisation) depends on neither 1 nor 3, and nothing in 3 needs it until
   an image tag is required at the first `env` apply. **The only genuine parallelism in
   the whole move.**
5. Phase 3 (network + data) → phase 4 (first rollout) → phase 5 (platform adapters) →
   phase 6 (cutover). A chain. No shortcuts.

**Inside phase 3 — the first `env` apply of a fresh environment**

6. The network module's **public** half — internet gateway, public subnets, routes, app
   security group — before any RunTask. There is no NAT gateway, so a task without a
   public IP cannot even pull its image.
7. **The cluster exists** before any RunTask. *Not an edge from a task definition.*
8. **The execution role's read on the master secret** before any RunTask. *Not an edge
   from a task definition either.*
9. **Every secret named in a task definition exists in the store**, before the name is
   added. This bites **here**, not at the cutover: the migrate task reads the master
   secret, and ECS resolves every entry in `secrets` before the container starts.
10. Task definitions applied → the migration RunTask.
11. Migrations applied → the app role can be created.
12. The app role exists → the web service can pass readiness. **This is why the first
    apply of a fresh environment is two applies** (see the `-target` section).

**Inside phase 5**

13. The shared-store gate is green → raise the task count above 1. For *every* store, not
    the one you thought of.

**Inside phase 6 — the cutover**

14. Images published to the registry → `env` is applied. The production root gives the
    image tags no defaults on purpose.
15. **The schema diff sits off the critical path — run it in week 1.** Nothing depends on
    it; that is the point.
16. The schema diff is **judged** → the restore.
17. Save the target's migration ledger → restore.
18. Truncate → replay.
19. Restore → re-run the migration's backfill.
20. The gates in order: `check-rls-coverage` → `check-app-role-grants` →
    `check-migration-preflight` → **`rls-cross-tenant-probe` LAST**.
21. Zone parity check green → NS delegation → **finished and verified well before the
    cutover window**. Propagation is up to 48 h in each direction; this is the longest-lead
    item in the phase and it must not sit next to the flip.
22. **Freeze the old database** (then wait 90 s) → flip DNS.
23. Acceptance is green → switch the old platform off. A separate action, later.
24. Origin locked — direct-to-load-balancer times out → trust the CDN's viewer headers.
25. The replacement scheduler is registered and **observed firing** → delete the old
    platform's cron entries.
26. Upload the SaaS keys → redeploy the service → register the app with the SaaS.

---

## The constraints, and the failure each one produces

### Build and infrastructure

| Before | After | If you get it wrong |
|---|---|---|
| bootstrap state | platform | `platform` has nowhere to write state; the bootstrap root is the only place Terraform ever runs on local state, and it migrates itself into the bucket it just created |
| platform | env | The env root reads the registry URL and both ECS role ARNs out of the platform remote state |
| operator permission set assigned **permanently** | anything touching state | Removing the last assignment drops the role ARN out of the state bucket's KMS key policy. **The state becomes unreadable.** Delegate the key policy to IAM (`:root`) so it cannot happen |
| the network module | the one-off task definitions can *run* | Without the **public** half — internet gateway, public subnets, routes, app security group — a RunTask cannot pull its image, because there is no NAT gateway |
| the cluster exists | any RunTask | A task **definition** is cluster-independent; only RunTask names a cluster. Targeting the definitions alone leaves you nothing to run in |
| the execution role's read on the master secret | any RunTask | The task dies at container start with `ResourceInitializationError`, which names nothing. The grant hangs off the *role*, not the task definition |
| **secrets exist in the store** | they are named in the task definition | ECS resolves **every** entry in `secrets` before the container starts. A name with no secret behind it is not an unset variable — it is a task that never starts. **This lands in phase 3, not at the cutover:** the migrate task already names the master secret |
| images published to the registry | `env` is applied | The image tags deliberately have **no defaults** in the production root: *"a default would mean nobody chose the commit production is on"* |
| migrations applied | the app role can be created | The role-creation script runs against a migrated schema |
| the app role exists | the service can pass its readiness check | The readiness probe answers 503 while the database is unreachable, and on a database with no migrations and no app role it always is. **This is why the first apply of a fresh environment is two applies** |

**The `-target` trap, stated once.** `-target` follows graph *edges*. The two-step apply
was written as "target the two task definitions and Terraform will pull in what they
need". It pulls in what they genuinely depend on — the VPC, the private subnets, the
database, the log group — and nothing else, **because nothing else is an edge from a task
definition**. The cluster, the secret-read policy and the public network are all required
and none of them is an edge. Corrected by running it twice and watching it fail twice.

**The corrected list.** Five targets, verified against
`assets/terraform/prod/env/main.tf`:

```bash
terraform -chdir=terraform/<env>/env apply \
  -target=module.network \
  -target=aws_ecs_cluster.this \
  -target=aws_iam_role_policy.execution_read_db_master_secret \
  -target=aws_ecs_task_definition.migrate \
  -target=aws_ecs_task_definition.dbtools \
  -var web_image_tag=<env>-<sha> \
  -var migrate_image_tag=<env>-<sha>-migrate \
  -var dbtools_image_tag=<env>-<sha>-dbtools
```

Then run the migration task, then bootstrap the app role, then apply again **with no
`-target` at all**. Step 1 is deliberately not the whole environment: no service, no
shared cache, no uploads bucket, no CDN.

**The consequence you hit next, and it looks like a bug.** A `-target` apply writes **no
root outputs**. `terraform output migrate_run_task_command` is empty until the full apply,
so the RunTask for step 2 has to be built by hand from `describe-subnets` /
`describe-security-groups`, or read out of the plan. Nothing is broken — that is simply
what `-target` does. Every runbook that says "read the RunTask line out of the outputs"
means *after step 3*.

### Data and cutover

| Before | After | If you get it wrong |
|---|---|---|
| the **schema diff** | anything that depends on it | Nothing — and that is the point. It is the one genuine unknown, it needs only a throwaway Postgres, and running it in week 1 takes three dependencies off the critical path (the target account existing, the source host's firewall admitting a per-task public IP, and a temporary secret holding the source connection string) |
| the schema diff is **judged** | the restore | A blind alignment of migration history is how you discover a missing policy in production |
| truncate | replay | The target is not empty — migrations seed rows, in exactly the tables the dump also carries |
| save the target's migration ledger | restore | A data-only dump carries the source's ledger. If the target is a migration ahead, adopting the source's ledger drops the row for a column that already exists, and the next deploy breaks |
| restore | re-run the migration's backfill | A backfill that ran on the target before the restore is undone by the restore |
| `check-rls-coverage` → `check-app-role-grants` → `check-migration-preflight` | **`rls-cross-tenant-probe` LAST** | The probe's cleanup used to revoke the app role's login unconditionally. Correct on a fresh environment, **destructive on a live one** — the secret store keeps a valid-looking value, Terraform reports nothing, and the only symptom is failed connections in the task logs |
| **freeze the old database** | flip DNS | While DNS caches still point at the old platform, writes there must hit a 503 rather than a database nobody is reading. The freeze flag is cached ~60 s, so wait 90 s |
| **acceptance is green** | switch the old platform off | These are not the same action and nothing forces them to be. Before: rollback is a DNS record. After: rollback is a redeploy, restoring the old environment variables, pointing DNS back, and **reconciling every write that landed in the new database — for which there is no tooling and no reverse sync** |
| zone parity check green | NS delegation | The records that break are never the ones you were working on: it is the MX that stops inbound mail, or the DKIM record that makes transactional mail start failing two days later, quietly, with no error anywhere in the application |
| NS delegation finished **and verified** | the cutover window | Propagation is up to 48 h *in each direction*. This is the longest-lead item in the phase and must not sit next to the flip |
| origin locked (direct-to-load-balancer times out) | trust the CDN's viewer headers | At one proxy hop an unlocked origin lets anyone who reaches the load balancer directly write their own rate-limit key and audit IP |
| the shared-store gate is green | raise the task count above 1 | Above one task a broken shared counter is exactly the weakening the shared store was added to remove — **and it fails quietly**, degrading to per-task in-memory counters while still serving traffic |
| the replacement scheduler is **registered and observed firing** | delete the old platform's cron entries | Deleting them on the belief that something else had taken over is how this project ran with zero background jobs for weeks, in every environment including production |
| upload the SaaS keys → redeploy the service | register the app with the SaaS | A SaaS that identifies an app by id *within an environment* will let a newer sync replace the URL. Registering staging into the production environment repoints production's reminders at staging |

### The one that is not an ordering constraint

Containerisation (phase 2) and network + data (phase 3) are genuinely independent. That
is the only real parallelism in the whole move, and with one person it buys nothing.
Everything else is a chain.

---

## Reversibility, per boundary

Write this into the migration ledger, because the moment you need it is the worst moment
to work it out.

| Point | Reversible? | The undo |
|---|---|---|
| Anything in phases 0–5, **non-production pass** | yes | `terraform destroy` on `env/`, which is also the documented way to stop paying for an idle staging. `platform/` survives on purpose. On the production pass, read the cutover rows instead |
| Account email addresses | **no** | They cannot be changed after account creation |
| Home region | **no** | Chosen once |
| **Removing the last assignment of the operator permission set** (phase 0.1) | **no, once it has happened** | There is none. The reserved SSO role ARN vanishes, it drops out of the state bucket's KMS key policy, and the state becomes unreadable — break-glass is the landing zone's execution role, and only if the key policy still admits it. **The undo is a prevention, and it belongs in phase 0.1:** delegate the state key policy to IAM (`:root`) rather than naming SSO role ARNs, so no assignment change can reach it |
| **The cross-tenant probe's cleanup revoking the app role's LOGIN** | yes — but only once you realise that is what happened | Re-run the role bootstrap script (`bootstrap-app-role.mjs`) as the dbtools task, or restate the password from the secret store: the stored value is still correct, the role simply cannot log in with it. Nothing reports the revocation — Terraform is clean, the secret looks valid, and the only symptom is failed connections in the task logs. Prevention: run the probe **last**, and supply `DATABASE_APP_PASSWORD` so its cleanup restores the real credential |
| **Freezing the old database** | yes | Unset the flag and wait ~60 s for the middleware cache. It is a flag, not a migration — which is why freezing costs 90 s and is never the thing to skip |
| **Raising the task count above 1** | yes | Lower the variable and apply. But a shared store that is not actually shared degrades **quietly** to per-task counters while still serving traffic, so the damage is the traffic served in between, not the setting |
| **Origin lockdown → trusting the CDN's viewer headers** | yes, in that order reversed | Turn the trust flag off **first**, then reopen the origin. Undoing them in the other order leaves a window in which an unlocked origin is trusted, which is precisely the forgery the lockdown exists to prevent |
| **Deleting the old platform's cron entries** | yes, and cheaply | Restore the entries — one commit, orthogonal to fixing the replacement scheduler. The expensive part is not the deletion but **not noticing**: a missing cron reports nothing, in any environment |
| NS delegation | technically yes, practically **no** | Up to 48 h each way. Treat it as one-way and finish it well before the cutover |
| Data restore (stage 1) | yes, at zero cost | The old database is untouched and still serving; the new one is a copy nobody reads. Abandoning costs only the restore time |
| DNS flip (stage 2), **before** the old platform is off | yes | Point the record back |
| DNS flip, **after** the old platform is off | **no, not cleanly** | Redeploy the old project, restore its environment, point DNS back, then reconcile whatever was written in the meantime. **That last step has no tooling.** Minutes to hours, not seconds |
| `terraform destroy` on the production env root | **no** | There is no plan-time block — `prevent_destroy` accepts only a literal, so making it true here would also make it true for staging, where destroying `env/` is a deliberate cost lever. Deletion protection on the database is real, so the database survives and the destroy *fails on that resource* — but everything Terraform reached first is already gone. **The outcome is an outage with the data intact, not a clean refusal.** Do not run it |

---

## The rule behind all of this

When you cannot tell whether something is an ordering constraint, ask what the failure
would look like. Every constraint on this page shares one property: **the failure does
not name the cause.** A task that never starts, an empty log stream, a login that says
"invalid credentials", mail that becomes a log line, a certificate error that reads like
a DNS typo. That is why the order is written down instead of derived each time.
