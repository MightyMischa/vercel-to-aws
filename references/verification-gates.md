# verification-gates.md — every gate, its pass condition, and its blind spot

A phase closes on a command, not on a judgement. This page is the list, in dependency
order.

**Every gate declares what it does not prove.** That is rule 4 of the skill, and it is the
line most likely to be dropped under time pressure — which is exactly when it matters.
A green run of an incomplete check is a green run of an incomplete check.

---

## Where the commands come from

Rule 1: **every operator step that depends on infrastructure gets an output**, so the
runbook is computed from the state rather than retyped. Nothing below in angle brackets is
a name to invent — it is read out of one of the two roots:

```bash
terraform -chdir=terraform/<env>/env      output -raw <name>    # a string
terraform -chdir=terraform/<env>/env      output      <name>    # a list, an object, or instructions
terraform -chdir=terraform/<env>/platform output -json <name>   # the form to pipe into jq
```

`-raw` prints a string and **fails on anything else**. These are instruction-shaped —
objects and lists whose value *is* the runbook, read them without `-raw`:
`secrets_before_go_live`, `two_task_preconditions`, `cloudfront_smoke_tests`,
`origin_lockdown_commands`, `custom_domain_status`, `dns_records_to_create`,
`legacy_uploads`, `inngest_wiring`, `cron_verify_commands` (staging only),
`db_durability` (prod only), and platform's `dns_next_steps`. Lists too:
`public_subnet_ids`, `web_endpoints`, `dns_nameservers`.

Plain values, `-raw` each: `vpc_id`, `app_security_group_id`, `ecs_cluster_name`,
`migrate_task_definition_family`, `dbtools_task_definition_family`, `migrate_log_group`,
`valkey_url`, `uploads_bucket_name`, `cloudfront_distribution_id`,
`certificate_arn` (staging only), and `migrate_run_task_command` — that last one is a
string only because it is a whole `aws ecs run-task` line, ready to paste.

From `platform/`: `oidc_trust_subject`, `github_publisher_role_arn`,
`github_migrate_role_arn`, `ecr_app_repository_url`, `ecr_buildcache_repository_url`,
`ecs_execution_role_arn`, and — prod only, phase 6 — `dns_zone_id`, `dns_nameservers`,
`dns_next_steps`.

Two things that will bite: **an output that exists in one root does not exist in the
other** (`certificate_arn` and `cron_verify_commands` are staging's; `db_durability`,
`secrets_before_go_live`, `two_task_preconditions`, `custom_domain_status` are prod's),
and **a `-target` apply writes no root outputs at all** — so on a fresh environment
`migrate_run_task_command` is empty until the second, untargeted apply.

---

## Phase 0 — landing zone

| Gate | Command | Pass | Does not prove |
|---|---|---|---|
| Identity is not root | `aws sts get-caller-identity --profile <p>` | An `AssumedRole` ARN containing `AWSReservedSSO_`, **never** `:root` | That nobody *can* use root — only that you are not |
| Accounts enrolled, no drift | Control Tower landing-zone status + per-account enrollment | All `Enrolled`, drift 0, landing zone `ACTIVE` | That the guardrails do what you think; read the SCP |
| Region deny is live | any API call in a non-governed region | `UnauthorizedOperation` | Anything about the management account — **SCPs do not apply to it** |
| Org trail | one multi-region trail with a KMS key | exists and is logging | That anyone reads it |
| Threat detection | detectors **and protection plans**, in *both* governed regions | enabled in both | Coverage of regions you did not govern |
| Budgets | ≥1 budget with 4 notifications incl. forecast | alerts armed | That anyone will act on them |
| No root access keys | credential report | none | That root is not *used* — the report lists keys, not console logins, and it is generated up to four hours stale, so a key minted minutes ago is absent from a green run |

## Phase 0.1 — operator permission set

| Gate | Command | Pass | Does not prove |
|---|---|---|---|
| The operator can do IaC without admin | any `terraform apply` that creates an **IAM role** | succeeds **without** `AWSAdministratorAccess` | That it cannot do too much — read the deny list separately |

---

## Phase 1 — IaC and pipeline foundation

This phase's gates are the model for the rest: each is falsifiable and none depends on
your application.

| Gate | Command | Pass | Does not prove |
|---|---|---|---|
| Idempotence | `terraform -chdir=terraform/<env>/platform plan` twice | second run empty | that an apply from a clean state produces the same thing |
| Locking works | a second `apply` while one holds the lock | fails with a lock error (a foreign `.tflock` makes `plan` abort with **HTTP 412**) | that the lock is released on crash |
| **The pipeline is real** | a CI run with **no repository secret configured at all**, assuming `github_publisher_role_arn` | pushes `hello-world:$SHA` into `ecr_app_repository_url` | anything about your app |
| The trust subject matches | `terraform -chdir=terraform/prod/platform output -raw oidc_trust_subject` against the `sub` a real job presents | byte-identical, **casing included** — `Production` is not `production` | that the environment keeps that name; a rename breaks every later run and the error names OIDC, not the rename |
| State split is real | `terraform -chdir=terraform/<env>/env destroy`, then `terraform -chdir=terraform/<env>/platform output` | `ecr_app_repository_url`, `github_publisher_role_arn` and `ecs_execution_role_arn` still print | that `platform/` is complete |
| Format gate | `terraform fmt -check -recursive <dir>` from the repo root | exit 0 | **Never pipe it** — `\| head` swallows the exit code |

> The pipeline gate is the whole point of the phase: it **proves the pipe, not the
> cargo**. If it depended on your image building, a container problem and a trust problem
> would look identical.

---

## Phase 2 — containerisation

| Gate | Command | Pass | Does not prove |
|---|---|---|---|
| Builds off the developer machine | the same build on the CI runner | succeeds | reproducibility — the build is not hermetic (at least one dependency is fetched from a vendor CDN) |
| Liveness without a database | run the image with a dead `DATABASE_URL`, hit the liveness route | **200** | readiness — that is a different endpoint, deliberately |
| Migrations actually apply | the `migrate` target against a throwaway Postgres **of the target major**, in the same CI job: `prisma migrate deploy`, then `prisma migrate status` | every migration applies; `prisma migrate status` says *Database schema is up to date!* | anything about your real data — see the schema diff in phase 6 |
| **No secret in the image** | `docker history` **and** a filesystem scan of the built image | no `.env`, no `*.pem` | that the *registry cache* is clean if an earlier build leaked — scan `ecr_buildcache_repository_url` too |
| The standalone output is complete | a `RUN` guard asserting the server entrypoint, the cache handler and the native binaries are present | all present | that they *work* — the smoke test does that |
| Production publish refuses bad inputs | `workflow_dispatch` the production publish with a missing build variable | **hard failure**, not a warning-and-placeholder | that the values are *correct* — add a literal check for the expected URL, which is what caught a CDN hostname being used by mistake |
| The published commit is reviewed | the workflow's ancestor check | the built commit is contained in the default branch | that it was *approved*. Containment is an ancestry test: a commit merged, then reverted, is still contained, and a branch with no protection produces the same green |

The ORM is **Prisma** throughout: `prisma migrate deploy` applies, `prisma migrate status`
reports. That is also why a separate `migrate` image target exists at all — the CLI is a
**devDependency**, so it is absent from the standalone output the runtime image ships.

Measured reference: runtime image 170 MB compressed / 472 MB unpacked, migrate 194/568,
boot < 1 s, 13.5 min on a standard CI runner.

---

## Phase 3 — network and data

Everything that has to reach the database runs as the **dbtools task family inside the
VPC** — the database has no route from anywhere else. Written once here, referenced as
`dbtools <command>` below and in phases 5 and 6:

```bash
E=terraform/<env>/env
NET="awsvpcConfiguration={subnets=[$(terraform -chdir=$E output -json public_subnet_ids | jq -r 'join(",")')],securityGroups=[$(terraform -chdir=$E output -raw app_security_group_id)],assignPublicIp=ENABLED}"
aws ecs run-task --launch-type FARGATE --network-configuration "$NET" \
  --cluster        "$(terraform -chdir=$E output -raw ecs_cluster_name)" \
  --task-definition "$(terraform -chdir=$E output -raw dbtools_task_definition_family)" \
  --overrides '{"containerOverrides":[{"name":"dbtools","command":["node","<script>"]}]}'
```

**Override only `command`.** Replacing `secrets` or `environment` strips
`DATABASE_APP_PASSWORD`, and the cross-tenant probe's cleanup then revokes the app role's
login — see phase 6.

| Gate | Command | Pass | Does not prove |
|---|---|---|---|
| Migrations via one-off task | `terraform -chdir=$E output -raw migrate_run_task_command`, run it, then read `migrate_log_group` | all migrations applied; a second task running `prisma migrate status` says up to date | that the schema matches *production* — that is phase 6 |
| No database URL in CI | grep the workflow and the repository/environment secrets | none exists; the task assumes `github_migrate_role_arn` and reads the managed master secret inside the VPC | that nobody can add one — pin it in the workflow header as a stated property |
| Tenant isolation *(if applicable)* | `dbtools node scripts/aws/rls-cross-tenant-probe.mjs` | own row visible; **foreign row returns 0 rows**; foreign write refused (`42501`) | anything about rows the policies do not cover — check the exempt list separately |
| Coverage *(if applicable)* | `dbtools node scripts/check-rls-coverage.js`, then `dbtools node scripts/check-app-role-grants.js` | every table enforced or on an explicit allowlist | that the allowlist is right |
| **Restore rehearsal** | point-in-time restore to a new instance, then run the same preflight against it (`db_durability` prints the retention this rests on) | **identity with source** — same migration count, same enforced-table count, same kill-switch state | that a *real* recovery is fast; the drill took **11 min to `available`**, a real one adds the repoint |
| Daily-run duration — **the scheduled dispatcher**, the one job that fans out to its sub-jobs inside a single request (taxonomy in `01b-jobs-taxonomy.md`) | time one invocation of it. On the platform that still runs it today, time the route directly; once the scheduler exists, `run-cron-job.mjs run-daily` prints `durationMs` on its own `[run-cron-job]` line | a measured number, and it is **below** the load-balancer idle timeout phase 4 sets (350 s here, against a 300 s budget nobody had ever measured) | that it stays that number. One run at today's data volume is not a worst case — re-measure before the timeout becomes load-bearing |

> The restore call needs **subnet group, security group and parameter group explicitly**,
> or it lands in a default VPC that does not exist in a Control Tower account, or without
> enforced TLS. And delete the drill instance afterwards or it keeps costing.

---

## Phase 4 — first rollout

| Gate | Command | Pass | Does not prove |
|---|---|---|---|
| Readiness | `curl -s "$(terraform -chdir=$E output -json web_endpoints \| jq -r '.[0]')/api/health"` | 200, `db: ok` | that the app is correct — it is two queries |
| Real routes | four GETs at the service endpoint. **Examples — replace them with your own:** `/auth/login`, `/auth/register`, a public legal page (`/legal/imprint`), the CSRF endpoint (`/api/csrf`). Only the first two are pinned by the assets; the other two are placeholders for whatever your tree calls them | 200; a protected route (`/dashboard`) 307s to the login of **its own** hostname | that anything *writes*. All four are GETs, and a route that renders is not a route that works — the mutating check is phase 6's acceptance |
| **Rollback executed** | apply the previous image tag, then forward again | health stayed 200 throughout | that a rollback works *under load* |
| Certificate | staging: `terraform -chdir=$E output -raw certificate_arn` → `aws acm describe-certificate`. Prod does **not** own its certificate: `terraform output custom_domain_status` prints how to request and read it. The records to enter come from `terraform output dns_records_to_create` | `ISSUED` | that it will **renew** — CAA is re-checked at renewal, 45–60 days before expiry |
| Load balancer idle timeout | `describe-load-balancer-attributes … idle_timeout.timeout_seconds` (Express exports no balancer ARN — read it with `aws ecs describe-express-gateway-service`) | your value (350 s here), not the 60 s default | that it survives — it does **not** come back from a Terraform apply |
| Listener rule | `describe-rules … HostHeaderConfig.Values` | contains **both** the managed hostname and yours, in **one** rule | that a redeploy preserved it |

---

## Phase 5 — platform adapters

**The unlock is the capability probe, and only it.** It runs from the dbtools task family
inside the VPC, so it needs no second task and is the one check that can be green *before*
the raise. The sequence, in one line: **capability probe green → raise `task_count` to 2
and apply → checks 1–3 below as *post*-raise confirmations.** `two_task_preconditions`
lists those three, and states that `terraform apply` verifies none of them.

The three gates below are written out in full because they are the model for judging any
"is it really shared?" claim.

### The capability probe (before raising the task count)

`dbtools node <your probe>`, with the store URL from
`terraform -chdir=$E output -raw valkey_url` and the *same client options the application
constructs* — otherwise a green run is evidence about a friendlier client than the one you
ship. Exercise the **real operation**, not a `PING`.

Pass: four values, each meaning something distinct.

| Value | What it proves |
|---|---|
| `PONG` | the socket completed TLS and the protocol handshake |
| first = `1` | the server executes your script at all |
| second = `2` | the counter is **shared and monotonic across two calls on one key** |
| ttl > 0 | the script armed an expiry, so the bucket cannot wedge |

Failure table — **only the first row is a code change**:

| Output | Meaning | Fix |
|---|---|---|
| `MOVED` / `ASK` / `CLUSTERDOWN` | the endpoint is cluster-mode; your standalone client constructor is wrong | switch to the cluster constructor |
| TLS/handshake error, or a hang before `PONG` | SNI or certificate | check `servername`; test with `openssl s_client` from inside the VPC |
| `connect ETIMEDOUT` | port or security group | the cache admits the app SG only; check the port — a reader endpoint is usually a different one and deliberately closed |
| `NOAUTH` / `WRONGPASS` | the cache grew an auth requirement | add credentials to the URL **and** the probe |

**Does not prove:** that every *other* multi-key call site works. This probe is
single-key by construction. Ask the question again per call site — that omission is
exactly how a per-task page cache shipped unnoticed.

**Then, absence as evidence:** grep the service logs for the client's own
cluster-mode warning banner over a window in which the store was exercised. It must be
empty — *and the reason it counts is that the banner is printed once per process at
error level and is exempt from the store's log throttle.* Without that sentence the grep
is superstition.

### The shared-counter gate (needs no attribution, and is therefore actually provable)

A limiter of N per window, hit from outside with both tasks serving:

- shared store ⇒ first refusal at request **N+1**
- per-task counters over two tasks ⇒ earliest possible refusal at **2N+1**

The gap is far wider than the store's mirror latency (one round trip), which is what makes
this a measurement rather than an approximation. Measured here: 401 on attempts 1–5,
**429 from 6**, i.e. `limit`, not `limit × tasks`.

**Staging only** — it trips a real security limiter and emits anomaly reports. The bucket
clears itself.

### Two tasks, one namespace

```bash
for i in $(seq 1 30); do curl -sS "$BASE/api/health" | jq -c '{taskId,version,rateLimitStore}'; done | sort -u
```

Pass: exactly two lines, differing **only** in `taskId`. That matters because `version` is
the cache namespace: two tasks reporting the same `version` *and* a healthy store is a
direct statement that both talk to one cache under one namespace.

**Does not prove** — and this is the honest part — that *this response* was served from an
entry the other task wrote. There is no way to attribute a cached read to a task unless
every response carries a task id. State the claim in graded form instead:

1. a non-empty key set under the reported namespace proves the handler **writes** to the
   shared store;
2. deleting one of those keys and seeing it reappear proves the read path **consults** it;
3. the only remaining per-task layer is a bounded local cache, and setting its TTL to 0
   for the duration of the check removes even that.

> If an acceptance criterion has no subject in your codebase — here, "the same page
> returns the same ISR state on both tasks", in a tree with no revalidating page — **say
> so and redirect the check.** Do not add a page purely to make the sentence true.

---

## Phase 6 — cutover

In order. The ordering of the last group is load-bearing; see `ordering.md`. `dbtools` is
the run-task block from phase 3, and `$E` is `terraform/prod/env`.

| Gate | Command | Pass | Does not prove |
|---|---|---|---|
| **Schema diff** | `LEGACY_DATABASE_URL=… node scripts/aws/schema-drift-report.mjs --out docs/operations` — locally, in week 1; it needs a throwaway Postgres, not the new instance | every deviation judged with one sentence. Exit code says the comparison **ran**, never that the schemas match — a dirty diff is a finding, not a failure | anything, if you passed `--no-acl`: that silently drops every GRANT and hides the whole security model |
| Dump sanity, **before replaying** | `grep -c '^COPY public\.' dump.sql` · `grep -nE '^(CREATE\|ALTER\|DROP\|GRANT\|\\restrict)' dump.sql` · `tail -c 200 dump.sql` | count equals the table count taken **from the source**; no DDL; no `\restrict`; the tail does not end mid-line | that the rows are *current* — that is the delta query below |
| Delta since the dump | the query below, read-only against the **source** | zero inserts and zero updates across the active tables | that nothing will arrive in the next minute — which is what the freeze is for |
| Restore completeness | `dbtools node scripts/aws/restore-dump.mjs s3://<bucket>/<key>` (`--dry-run` first), then count rows per table | row counts match, table count matches (here: 164 tables, 70 086 dump rows vs 70 084, the difference being a deliberate ledger substitution) | correctness of the data. Equal counts on a truncate-and-replay say nothing about a column the restore never touched |
| Gate 1 — coverage | `dbtools node scripts/check-rls-coverage.js` | clean | that the exempt allowlist is right. A table moved onto it passes this gate forever, silently |
| Gate 2 — grants | `dbtools node scripts/check-app-role-grants.js` | clean | that the policies under those grants exist. Correct grants on a table with no policy read every tenant |
| Gate 3 — preflight | `dbtools node scripts/check-migration-preflight.js` | clean (ledger, drift, DDL privilege, RLS posture, kill switch) | that the migrations are *right* — a schema faithfully matching a wrong migration passes |
| **Gate 4, LAST** | `dbtools node scripts/aws/rls-cross-tenant-probe.mjs` | **4/4** — own row visible, cross-tenant read 0 rows, no other tenant id reachable, cross-tenant write refused (`42501`) | coverage. It proves two clubs against one model; every other table is gate 1's problem |
| **Pre-traffic gate** | the `--resolve` curl below, **while the old platform still serves** | `200 tls=0` | that real traffic will work — but a failure here costs nothing and the cutover is simply called off |
| Zone parity | `node scripts/aws/dns-parity-check.mjs --zone-id "$(terraform -chdir=terraform/prod/platform output -raw dns_zone_id)" --old <old-ns>`; `dns_next_steps` prints the order | every record in the new zone answers identically to the still-authoritative nameservers | **the other direction** — a record that exists at the old provider and was never copied is invisible, because you cannot enumerate a zone you do not control. The registrar's export is the only thing that closes it, and **both halves are required** |
| Origin lockdown | `terraform -chdir=$E output origin_lockdown_commands`, then its step 7 curl against the balancer's own name | a direct request to the load balancer's own hostname **TIMES OUT** | — a 200 there means the origin is still open and you must not enable viewer-header trust |
| **Acceptance, before switching the old platform off** | the 30-request `/api/health` loop from phase 5, then a real login, then **one** mutating route that writes and reads back | health 200 with all subsystems ok and two task ids; the login succeeds; the write is readable | that the old platform can be switched off. Everything still pointing at it — absolute blob URLs (`terraform output legacy_uploads`), a peer system's shared secret, a webhook nobody inventoried — is found by looking, not by a green health check |

**The delta query.** Read-only, against the source, with the dump's own timestamp. Pick the
tables by write volume rather than by intuition:

```sql
SELECT relname, n_tup_ins, n_tup_upd            -- choose the ~30 busiest
  FROM pg_stat_user_tables ORDER BY n_tup_ins + n_tup_upd DESC LIMIT 30;

-- then, one block per table, all in one statement:
SELECT 'athletes' AS t,
       count(*) FILTER (WHERE "createdAt" > timestamptz '2026-08-29 22:14:00+00') AS ins,
       count(*) FILTER (WHERE "updatedAt" > timestamptz '2026-08-29 22:14:00+00') AS upd
  FROM public.athletes
UNION ALL
SELECT 'trainings',
       count(*) FILTER (WHERE "createdAt" > timestamptz '2026-08-29 22:14:00+00'),
       count(*) FILTER (WHERE "updatedAt" > timestamptz '2026-08-29 22:14:00+00')
  FROM public.trainings;
```

**All zero lets you skip the re-dump, and the window drops from ~15 minutes to ~3.**
Measured on the day: zero inserts across 15 tables, zero updates across 14, newest login
older than the dump. Run it **immediately before the freeze**, not the night before.
**Freeze anyway** — it is 90 seconds. Its blind spot is structural: a table with no
`updatedAt` contributes inserts only, and a table with neither timestamp cannot be
measured this way at all — name those tables rather than letting the query imply it covered
them.

**The pre-traffic gate, both shells.** `tls=` is curl's `%{ssl_verify_result}` write-out:
**`0` means the certificate chain verified**; anything else is an OpenSSL verify code and
the gate has failed, whatever the status code says.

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

Use `curl.exe`, not PowerShell's `curl` alias for `Invoke-WebRequest` — it has neither
`--resolve` nor `-w`. Wait for `aws cloudfront wait distribution-deployed` first: a test
before the config lands measures the old state and looks exactly like a failure.

**Gate 4 runs last** because its cleanup used to revoke the app role's login
unconditionally — correct on a fresh environment, destructive on a live one, visible only
as failed connections in the task logs. The defusal is `DATABASE_APP_PASSWORD`, which the
dbtools task definition already injects, which is why the override must name `command`
and nothing else.

---

## The rule this page encodes

Every gate above shares one property with the traps in `gotchas.md`: **the failure does
not name the cause.** A task that never starts. An empty log stream. A login that says
"invalid credentials". Mail that becomes a log line. A certificate error that reads like a
DNS typo. A cache that is not shared but reports healthy.

That is why these are commands with pass conditions rather than a checklist of
intentions — and why each one carries the sentence about what it cannot see.
