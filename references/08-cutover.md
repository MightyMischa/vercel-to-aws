# 08 — cutover (phase 6)

The ordered path from an empty production account to the production hostname being served from
the new platform. Fifteen defects were found here, and **not one came from reading the code**.
Re-read `references/ordering.md` first: its "Data and cutover" table is this phase's dependency
graph. Everything an agent cannot do — an apply, a DNS record, a secret value, a repository
setting — goes into **one operator block**, handed over together rather than across a day.

## 0 · Decisions, stated so they are not re-litigated

| # | Decision | Consequence |
|---|---|---|
| D1 | Scheduled jobs run from **the scheduler → one-off task**, not the event-driven SaaS | The clock-anchored schedules come back. The **event-anchored durable sleeps** (wake 24 h before a movable event, cancellable, self-superseding) stay dark — no scheduler expresses them. Separate phase, explicitly not part of the migration |
| D2 | The window is "when P0–P7 are green", not a date | The schema diff is the one genuinely unknown cost. Planning toward a date prices it at zero |
| D3 | The zone moves to cloud DNS **immediately, in parallel with P3/P4** | Removes the CAA blocker permanently. **Longest-lead item in the phase** — up to 48 h — so it must not sit next to the flip |
| D4 | Production database one class up, Single-AZ, **two tasks** | Multi-AZ is an in-place flag: promote later without moving the endpoint or the data |
| D5 | **The schema diff runs locally, in week 1** | Takes three dependencies off the critical path |
| D6 | **The old platform stays up at least 24 h after acceptance. Take that as the default.** | This project decided the opposite ("off immediately") and **overrode its own decision on the day**, for the reason §10 gives: once the old platform is off, stage 2's rollback stops being a DNS record. Switch-off is a separate, later, deliberate action |

**Sub-packages, in order.** P0 finish the non-production environment · P1 scheduled jobs, proven
on staging first (**blocks the cutover** — after the flip there is no fallback) · P2 the
production build pipeline · P3 production infrastructure, `bootstrap` → `platform` → `env` · P4
production secrets incl. the carry-over class · P5 migrations and the schema diff · P6 data
restore then the four gates inside the VPC · P7 DNS and certificate, **operator only** · P8 the
cutover, two stages, each with a written rollback. **These P-numbers are sub-packages inside
phase 6**, unrelated to SKILL.md's phases 0–7: "P3" here is production infrastructure, not
network+data; "P5" here is the schema diff, not platform adapters.

**P3's first apply of `env` is two applies**, and `ordering.md`'s `-target` section says why:
`-target` follows graph *edges*, so targeting the two one-off task definitions pulls in the VPC,
private subnets, database and log group — but **not** the cluster (a task *definition* is
cluster-independent; only RunTask names one), **not** the execution role's read on the master
secret (it hangs off the role), and **not** the public half of the network (no NAT gateway, so
every RunTask needs a public IP and a route to an internet gateway). Name all five, migrate and
bootstrap the app role, then apply in full. A `-target` apply writes **no root outputs**, so
`terraform output migrate_run_task_command` is empty until then.

---

## P5 — the schema diff, and the method

**Get the one genuine unknown off the critical path.** A hand-applied production history means
a database built by replaying migrations from empty is not guaranteed to match the one whose
data is about to be restored into it, and if it does not, the restore fails or half-succeeds.
The obvious place to run the comparison is the dbtools task, the only thing that can reach the
new instance — but **it does not need the new instance.** It needs the *schema the migrations
produce*, reproducible in any throwaway Postgres, so running it locally in week 1 removes three
dependencies: the production account existing, the legacy host's firewall admitting a per-task
public IP, and a temporary secret holding the legacy connection string.

**Two comparisons, not one.** `prisma migrate diff --from-url "$FRESH" --to-url "$LEGACY"
--script` reads *"SQL that would turn the freshly-migrated schema into production's"* — every
statement is drift production has that replaying the migrations does not produce, i.e. exactly
what a data-only restore trips over (run the reverse too; that is a different, less dangerous
class). Then a **normalised textual diff of `pg_dump --schema-only`** from both, because the ORM
diff sees only what the ORM models — tables, columns, indexes, constraints, enums. **A clean ORM
diff says nothing at all about a missing policy:** the security model lives in policies, `FORCE
ROW LEVEL SECURITY` flags, functions, triggers and grants, created by raw SQL inside migrations.

**`--no-acl` is the obvious flag to pass to a schema dump, and it silently drops every GRANT.**
The freshly-migrated dump here contains `CREATE POLICY 115`, `ROW LEVEL SECURITY 218`, `GRANT
495`; `--no-acl` would have dropped all 495 without a word, leaving a report that looks thorough
and cannot see half of what *"did production receive the security migrations"* means. Two
further properties, both deliberate: **the exit code says the comparison RAN, never that the
schemas match** (a dirty diff is a finding, not a failure), and **the source is only ever
read**, its URL never printed, logged or written into an artefact — never echo `argv` on
failure, and never pass the legacy URL as a RunTask environment override, which lands it in the
API call and from there in the audit trail. Upload it as a temporary secret, delete it after.

**Acceptance:** a committed artefact with **one sentence of judgement per statement** — assess,
do not blindly align, because some drift is production having something the migrations should
also produce (fix the migration), some is production carrying something dead (drop it), some is
an index that only matters at production's volume. The precedent artefact was 20 statements, all
additive. A clean diff makes the rest boring; a dirty one is a day of its own.

---

## P6 — the restore, and the four gates

**Where this runs.** Unlike the schema diff, the restore *does* need the new instance, which
lives in private subnets — so it runs **inside the VPC as the `<project>-dbtools-<env>` task**,
with the dump **fetched from S3**, not streamed from the source: streaming would need the source
host's firewall to admit a task address, and without a NAT gateway every RunTask gets a **fresh
public IP**, so the rule would have to be wider than the problem. The dbtools role's S3 read is
scoped to one prefix of the state bucket, deliberately not the uploads bucket — a database dump
does not belong behind a CDN even for the minutes it exists.

**Two session settings, both found by reading the schema rather than by a failed run.**

| Setting | Why | The alternative that does not work |
|---|---|---|
| `SET session_replication_role = 'replica'` | A `--data-only` dump has no reliable table order for **circular foreign keys**. This disables FK triggers for the session | `ALTER TABLE … DISABLE TRIGGER ALL` is the usual advice and needs a **true superuser**. The managed master is not one |
| `SET app.bypass_rls = 'on'` | Every table carries `FORCE ROW LEVEL SECURITY`, which applies **to the owner too**. Without it the policies filter the import row by row — **silently, because a policy does not error, it just matches nothing** | none |

Dump with `--data-only --schema=public --no-owner --no-privileges`; anything wider drags in
extensions and grants for roles that do not exist on the target. **Take the dump through a
container** on the target engine's image — a local client one major version ahead truncated the
first attempt **silently at 8 of 164 blocks**.

**The sanity gate, before anything is replayed.** Derive the expected block count from the
**source database** — `SELECT count(*) FROM information_schema.tables WHERE table_schema =
'public' AND table_type = 'BASE TABLE'` (164 in this project), since `pg_dump --data-only` emits
one COPY per table. Never take it from the dump you are checking: that is the dump agreeing with
itself and proves nothing.

```bash
grep -c '^COPY public\.' dump.sql                                  # must equal that count
grep -nE '^(CREATE|ALTER|DROP|GRANT|\\restrict)' dump.sql | head   # must be empty
tail -c 200 dump.sql                                               # must not end mid-line
```

Block count, no DDL, no `\restrict`, tail not mid-line. Otherwise stop. **The replay runs in one
transaction** (a half-restored database is worse than an empty one); ~2 minutes for ~11.6 MB
here, a data point from one 164-table database rather than a budget for yours.

1. **Save the target's migration ledger**, aborting if the row count is not what you expect (123
   here — take yours from `SELECT count(*) FROM "_prisma_migrations"` on the target after P5),
   and write it to the log so it survives a failed run. A data-only dump carries the *source's*
   ledger; if the target is a migration ahead, adopting it drops the row for a column that
   already exists and the next deploy breaks.
2. **Truncate first.** The target is not empty — migrations seed rows, in exactly the tables the
   dump also carries.
3. Replay with `psql -v ON_ERROR_STOP=1 --single-transaction`; the preamble must not `BEGIN`.
4. **Restore the saved ledger.**
5. **Re-run the migration's backfill** — one that ran on the target before the restore is undone
   by it. Skipping it here would have made the first scheduled run write to historical records.
6. Verify.

**The four gates, in this order, all as the dbtools family inside the VPC:**
`scripts/check-rls-coverage.js` (does every public table have RLS or stand on the exempt list?)
→ `scripts/check-app-role-grants.js` (DML everywhere, SELECT-only on global reference tables?)
→ `scripts/check-migration-preflight.js` (ledger, drift, DDL privilege, RLS posture, kill
switch) → **`scripts/aws/rls-cross-tenant-probe.mjs` LAST**.

```bash
NET='awsvpcConfiguration={subnets=[<public-a>,<public-b>],securityGroups=[<app-sg>],assignPublicIp=ENABLED}'
aws ecs run-task --region <region> --cluster <project>-prod --launch-type FARGATE \
  --task-definition <project>-dbtools-prod --network-configuration "$NET" \
  --overrides '{"containerOverrides":[{"name":"dbtools","command":["node","scripts/check-rls-coverage.js"]}]}'
```

**Why the probe is last, and the variable that defuses it.** Its cleanup used to end with `ALTER
ROLE <app_role> WITH NOLOGIN PASSWORD NULL`, unconditionally — correct on a fresh environment
where the role never had a credential, **destructive on a live one:** it discards the password
the running tasks authenticate with, the secret store keeps a valid-looking value, Terraform
reports nothing, and the only symptom is failed database connections in the task logs. Phase 6
runs it *after* the restore and after `scripts/aws/bootstrap-app-role.mjs`, so the old behaviour
would have broken production at the last gate before cutover.

The defusal has a name: **`DATABASE_APP_PASSWORD`**. The probe refuses to run against a role
that already has LOGIN unless that variable is present, and restates the real credential in its
`finally` cleanup when it is, so a probe that fails halfway still leaves the role usable. The
`<project>-dbtools-prod` task definition **already injects it** from
`<project>/prod/DATABASE_APP_PASSWORD` in the secret store — which is why the safe invocation is
the plain one: **override only `command`, never `secrets` or `environment`.**

```bash
--overrides '{"containerOverrides":[{"name":"dbtools","command":["node","scripts/aws/rls-cross-tenant-probe.mjs"]}]}'
```

An override that replaces the container's `secrets`/`environment`, or a run of the script from
anywhere else, still has the old behaviour. Acceptance: 4/4 — own row visible, cross-tenant read
**0 rows**, no other tenant id reachable, cross-tenant write refused by `WITH CHECK` (`42501 new
row violates row-level security policy`).

---

## P4 — the carry-over secret class

**Production is not green-field.** It inherits a database about to be restored and a peer system
already live, so ask continuously: *what does the restored database point at that does not travel
in the dump?* A first *creation* of these has exactly the effect of a rotation with no backfill.
The generator **refuses** them for production and exits 1, with a per-name `--allow-fresh` escape
and deliberately **no blanket `--force`** — a blanket flag would let one green-field decision wave
through the key that orphans every authenticator. `terraform output secrets_before_go_live` prints
both lists (names already in the task definition; names to upload *before* adding them to it) with
what breaks per missing name.

| Secret | A fresh value would… | Reversible? |
|---|---|---|
| TOTP encryption key | orphan every enrolled authenticator | **no** — re-enrolment only |
| Calendar/feed token key | invalidate every subscribed feed | no |
| Marketing inbound secret | make the peer system's submissions 401 | yes — update both halves in one window |
| Session / admin JWT secrets | log every user and admin out | yes |
| Trusted-device secret | void every long-lived device cookie | yes — one extra 2FA prompt |

**The two that cannot be guarded in code.** First, **the TOTP encryption key, behind mandatory
admin 2FA**: ciphertext lives in the database, the decrypt function derives its key from the
variable, and **there is no previous-key fallback** — a fresh key locks every admin out,
break-glass being a per-admin `UPDATE`. It *is* survivable, and saying so precisely decides
between an announcement and an outage: backup codes are hashed, not encrypted with this key, and
the verify route branches cleanly — authenticator codes fail (as an unguarded **500**, not a
friendly "wrong code"), **backup codes still log you in**, and re-enrolment then works. Second,
**the push keypair**: the browser binds a subscription to the public key it was created with, and
those subscriptions come across in the restored database, so a *fresh* pair is **internally
consistent**, passes every check the build makes, and silently orphans every subscription. The
generator cannot guard it, because it is *uploaded*, not generated — prove the local copy is
production's instead, by deriving the public point from the private scalar (P-256) and comparing
it against the public value the old platform returns.

The old platform may simply not give the others back: here the values that mattered were
**sensitive** environment variables, write-only by design, returned as `NAME=""` — only 38 of 80
pulled with a value, so carrying over was never actually available and the operator chose rotation
knowingly. Order matters at the end: **upload the secret, then add its name to the task
definition's list.** ECS resolves every entry in `secrets` before the container starts, so adding
the name first turns a degraded feature into a service that will not start
(`ResourceInitializationError`, which names nothing).

---

## P7 — DNS

**Zone parity, before the delegation.** Enumerate the record set out of the new zone and ask
**both** sets of nameservers, directly and authoritatively, for every record in it; refuse to pass
on any difference. Never compare the apex `SOA` and `NS` — they are the delegation itself, and
comparing them fails every run and teaches the operator to ignore the tool. **What it cannot
prove, stated in its own header:** a record that exists at the old provider and was never copied
is invisible, *"because there is no way to enumerate a zone you do not control"*. The other half
is the **registrar's export**, and only that — *"a green run of this script against an incomplete
zone is a green run against an incomplete zone."* The records that break are never the ones you
were working on: the MX that stops inbound mail, or the DKIM record that makes transactional mail
start failing two days later, quietly, with no error anywhere in the application. Get a full zone
export from the registrar panel; probing finds only what you already knew to ask for.
`terraform output dns_records_to_create` prints the records this environment needs, and
`custom_domain_status` prints where the certificate stands.

**Delegation is up to 48 h in each direction.** Not part of the cutover window, finished *and
verified* well before it, and the one thing here that does not roll back.

**The A-record path that removed the CAA blocker with zero downtime.** The name was a CNAME to the
old platform, so CAA chased it there (`06-first-rollout.md` has the analysis). Swapping the CNAME
for **A records pointing at the same old platform** made the name stop being an alias, so CAA
climbed to the CAA-free apex and the certificate issued — while the old platform kept serving.
Measured: `200` with a valid certificate on all three addresses. Done 2.5 h early, with a
one-record rollback batch prepared and 15 minutes of watching. `CAA_ERROR` at the request means
the DNS change did not take, and **a failed certificate is not repairable** — request a new one.

---

## P8 — the cutover

**The pre-traffic gate.** The most important test of the day, because failing it costs nothing:
prove the certificate and the alias **while the old platform still serves every real visitor**, by
resolving the hostname to the distribution yourself.

```bash
CFIP=$(getent hosts <distribution>.cloudfront.net | head -1 | cut -d' ' -f1)
curl -s --resolve app.<domain>:443:$CFIP -o /dev/null \
  -w '%{http_code} tls=%{ssl_verify_result}\n' https://app.<domain>/api/health/live
```
```powershell
$CFIP = (Resolve-DnsName <distribution>.cloudfront.net -Type A).IPAddress | Select-Object -First 1
curl.exe -s --resolve "app.<domain>:443:$CFIP" -o NUL `
  -w "%{http_code} tls=%{ssl_verify_result}`n" https://app.<domain>/api/health/live
```

Expected `200 tls=0`. Anything else: cancel the window; nothing has happened. Wait for
`aws cloudfront wait distribution-deployed` first — a config change takes minutes, and a test
before that measures the old state and looks exactly like a failure.
`terraform output cloudfront_smoke_tests` prints the per-behaviour checks.

**The split-brain guard, and where the maintenance flag lives.** It is a **row in the database**
(`system_settings.maintenanceMode`), read by middleware through an internal endpoint and **cached
~60 s per running instance**; when true, state-changing methods answer **503** while GETs keep
working, and **admin routes are exempt**. Two consequences the sequence depends on. First: **set
it on the OLD database before the flip, then wait 90 seconds** (60 s cache plus margin) — while
DNS caches still point at the old platform, a write there must hit a 503 rather than land in a
database nobody is reading, and because admin routes are exempt, no admin action may happen in
that window on either side. Second: **the restore carries the flag across.** It is an ordinary row
in an ordinary table, so a dump taken while the old side is frozen arrives with `maintenanceMode
= true` already set — deliberately: the new platform comes up frozen, acceptance runs against it
frozen, and releasing is a single `UPDATE` **on the new database** (step 5). You set it once and
clear it once, on the other side.

Measure before you re-dump: on the day, a delta query against the source found **zero inserts and
zero updates** across 29 checked tables since the previous night's dump — collapsing the window
from ~15 minutes to ~3. The freeze was still taken.

**The order on the day.** Schedule the window against your own cron clock; here the schedules run
03:00–07:00 UTC and the window was 13:00 UTC, so no job fell inside it.

1. Freeze the old database (`UPDATE system_settings SET "maintenanceMode" = true`), wait 90 s.
2. Re-dump if the delta says so, sanity-gate it, replay it (ledger → truncate → restore → ledger
   back → backfill → verify).
3. Flip DNS. TTL 60 means about a minute.
4. **Acceptance, still frozen.** One request reaches one task, so loop:
   `for i in $(seq 1 30); do curl -sS https://app.<domain>/api/health | jq -c '{taskId,version,db,rateLimitStore}'; done | sort -u`
   → exactly **2 lines, differing only in `taskId`**, both `db ok` and `rateLimitStore ok`
   (`terraform output two_task_preconditions` states what the second task assumes). Then confirm
   a protected route still redirects.
5. Release maintenance mode **on the new database**. Then a real login, and **one** mutating
   action read back.
6. Origin lockdown — every step of `terraform output origin_lockdown_commands`. Step 7 **must**
   answer TIMEOUT; a 200 there means steps 4–5 did not take.
7. **Only then** turn on trust of the CDN's viewer headers.
8. In the same window: set the shared secret on the peer system, or its submissions 401.

---

## §10 — the rollback, written before the cutover rather than during it

The moment either stage is in trouble is the worst moment to work out what the undo is.

**Stage 1 — data.** Restore into the new database, point the app at it. Nothing user-visible has
moved; the old database is untouched and still serving; the new one is a copy nobody reads.
**Rollback: none needed — abandoning stage 1 costs the restore time.** The one thing that makes it
irreversible is writes landing in both, which is what the freeze prevents.

**Stage 2 — DNS.** Reversible by pointing the record back — **only until the old platform is
switched off.** After that it is: redeploy the old project; restore its environment variables,
including the database URL pointing back; point DNS back; and **reconcile every write that landed
in the new database in the meantime** — a step with **no tooling and no reverse sync**. Minutes to
hours, not seconds.

| Point in time | Rollback |
|---|---|
| after the DNS-shape change (CNAME → A) | one record, 60 s |
| after the alias apply | nothing needed; no traffic flows through the CDN yet |
| after the flip, before maintenance mode is released | point the record back; the old database is untouched and still frozen, so nothing has diverged |
| after maintenance mode is released | **the boundary.** Redeploy plus manual reconciliation |

**That is the whole argument for making the go/no-go decision on the acceptance checks BEFORE the
old platform goes off, and why D6 sets 24 hours as the default.** Nothing forces acceptance and
switch-off to be the same action.

**The upload collision, found two days before the window.** `pg_dump` moves the rows, not what the
rows point at: one upload caller's fallback stored **absolute old-platform blob URLs** (see
`07-platform-adapters.md`), so switching the old platform off turns every one of those into a 404
that no rollback step restores — `terraform output legacy_uploads` names them. Decide *before* the
window: copy-and-rewrite (the only option that makes switch-off safe), keep the blob store alive
and retire it separately, or accept the loss after counting the rows.

---

## What this phase does not establish

- **That the old platform can be switched off.** Acceptance and switch-off are separate actions on
  purpose. Everything still pointing at the old platform — blob URLs, a peer system's shared
  secret, a webhook you did not inventory — is found by looking, not by a green health check.
- **That the delegation can be undone**, inside a useful timeframe. Treat it as one-way.
- **That the event-anchored background work runs.** The clock-anchored schedules are back; the
  durable-sleep pipeline is still dark, and that is an explicitly separate phase.
- **That §10's reconciliation step works.** No tooling, never exercised — crossing the
  maintenance-mode release is a one-way door.
- **That every record moved.** The parity check proves the new zone matches for everything *in* it.
  The registrar export is the other half, and only a human has it.
