# AWS staging — runbook

The staging database lives in private subnets and is reachable from nothing but
the ACME task security group. Everything below therefore runs **inside the
VPC as a one-off Fargate task**, never from a laptop or a GitHub runner.

| | |
|---|---|
| Instance | `acme-staging` · PostgreSQL 17 · `db.t4g.micro` · Single-AZ · gp3 20 GB |
| Endpoint | `acme-staging.abcd1234efgh.eu-central-1.rds.amazonaws.com:5432` |
| Master credential | RDS-managed secret `rds!db-…`, rotated by RDS every 7 days — never in Terraform state, never in GitHub |
| Backups | automated, 7 days retention → point-in-time restore |
| Cluster | `acme-staging` (ECS) · log group `/acme/staging/migrate` |
| Task families | `acme-migrate-staging` (Prisma CLI) · `acme-dbtools-staging` (the repository's gates and probes) |
| Terraform | `terraform/staging/env` (`AWS_PROFILE=acme-staging-tf`) |

The two task families exist because they carry different images: the migrate
image is a lean Prisma CLI that runs on every deploy, the dbtools image carries
the full dependency tree so `scripts/` can run. Both take `PGHOST/PGPORT/
PGDATABASE` as environment and `PGUSER/PGPASSWORD` as two Secrets Manager JSON
keys; the entrypoints assemble the URL at start, which is what makes a password
rotation a non-event.

## Running anything against the database

```bash
export AWS_PROFILE=acme-staging-tf
NET='awsvpcConfiguration={subnets=[subnet-0aaaaaaaaaaaaaaaa,subnet-0bbbbbbbbbbbbbbbb],securityGroups=[sg-0aaaaaaaaaaaaaaaa],assignPublicIp=ENABLED}'

# migrations (the workflow .github/workflows/migrate-staging.yml does this)
aws ecs run-task --region eu-central-1 --cluster acme-staging \
  --task-definition acme-migrate-staging --launch-type FARGATE \
  --network-configuration "$NET"

# any gate or probe: override the command
aws ecs run-task --region eu-central-1 --cluster acme-staging \
  --task-definition acme-dbtools-staging --launch-type FARGATE \
  --network-configuration "$NET" \
  --overrides '{"containerOverrides":[{"name":"dbtools","command":["node","scripts/check-rls-coverage.js"]}]}'
```

`assignPublicIp=ENABLED` is not optional: there is no NAT gateway, so a task
without a public address cannot pull its image from ECR.

Reading the output — **on Windows use PowerShell with `$env:PYTHONUTF8="1"`**,
because the AWS CLI aborts with `'charmap' codec can't encode` as soon as a log
line contains a box-drawing character:

```powershell
$env:PYTHONUTF8="1"
aws logs get-log-events --region eu-central-1 `
  --log-group-name /acme/staging/migrate `
  --log-stream-name "dbtools/dbtools/<task-id>" --start-from-head --output json |
  ConvertFrom-Json | ForEach-Object { $_.events.message }
```

A stream can still be empty seconds after the task stopped. Ask again before
concluding the task produced nothing.

## The gates

| Command | Answers |
|---|---|
| `node scripts/check-rls-coverage.js` | does every public table either have RLS or stand on the exempt list? |
| `node scripts/check-app-role-grants.js` | does `acme_app` have DML everywhere, and is it SELECT-only on the global reference tables? |
| `node scripts/check-migration-preflight.js` | ledger, drift, DDL privilege, RLS posture, kill-switch state |
| `node scripts/aws/rls-cross-tenant-probe.mjs` | does RLS actually deny a foreign tenant, read and write? |

The probe is the only one that writes: it gives `acme_app` a throwaway LOGIN,
seeds two clubs, proves the isolation, then deletes its rows and takes LOGIN
away again — cleanup runs in `finally`, so a failed expectation still restores
the database. If a run is killed mid-way, check for leftovers:

```sql
SELECT id FROM "Club" WHERE id LIKE 'rlsprobe-%';
SELECT rolcanlogin FROM pg_roles WHERE rolname = 'acme_app';  -- expected: false
```

### Result of the first run (2026-08-27, phase 3)

- 121 migrations applied, `migrate status` up to date.
- RLS coverage OK · `acme_app` grants OK · preflight clear.
- 109 tables with RLS enabled, 55 without (the exempt list), kill switch
  `global_disable` **off** — RLS is enforcing.
- Cross-tenant probe 4/4: own row visible, foreign row **0 rows**, no other
  `clubId` reachable at all, and a write into the foreign tenant refused with
  `42501 new row violates row-level security policy`.
- Schema drift versus `prisma/schema.prisma`:
  `docs/operations/aws-staging-schema-drift-2026-08-27.sql` — 20 statements,
  all additive from the database side.

## Valkey — the gate

`RATE_LIMIT_BACKEND=valkey` + `VALKEY_URL` are set on the service, and that is
not the same as proving the cache works. **This gate must come back green
before `task_count` goes above 1**, because above one task a broken shared
counter is precisely the brute-force weakening the cache was added to remove —
and it fails quietly: the store degrades to per-task in-memory counters, keeps
serving traffic, and says so in one throttled warning a minute.

What is unproven, specifically: AWS documents ElastiCache Serverless as
**cluster-mode enabled**, and `src/lib/rate-limit-store-valkey.ts` connects with
ioredis' **standalone** constructor (`new Redis(url)`), on the reasoning that
one endpoint fronting one virtual shard never emits a MOVED/ASK redirect. No
real endpoint has answered that client yet.

```bash
export AWS_PROFILE=acme-staging-tf
NET='awsvpcConfiguration={subnets=[subnet-0aaaaaaaaaaaaaaaa,subnet-0bbbbbbbbbbbbbbbb],securityGroups=[sg-0aaaaaaaaaaaaaaaa],assignPublicIp=ENABLED}'
terraform -chdir=terraform/staging/env output -raw valkey_url   # paste into the file below
```

The dbtools task is the right runner: it carries the full dependency tree (so
`require('ioredis')` resolves) and it runs with the app security group, which is
the only source the Valkey security group admits. The task definition does not
carry `VALKEY_URL`, so the probe passes it as an environment override.

Write `valkey-probe.json`, replacing `<VALKEY_URL>` with the value above:

```json
{"containerOverrides":[{"name":"dbtools","environment":[{"name":"VALKEY_URL","value":"<VALKEY_URL>"}],"command":["node","-e","const R=require('ioredis');const u=process.env.VALKEY_URL;const c=new R(u,{enableOfflineQueue:false,connectTimeout:5000,commandTimeout:5000,maxRetriesPerRequest:1,tls:{servername:new URL(u).hostname}});c.on('error',e=>console.error('CLIENT_ERROR',e.message));const ready=()=>new Promise((res,rej)=>{const t=setTimeout(()=>rej(new Error('TLS may be up but READY never arrived')),15000);c.once('ready',()=>{clearTimeout(t);res()});c.once('error',e=>{clearTimeout(t);rej(e)})});const s=\"local c = redis.call('INCR', KEYS[1]) if c == 1 or redis.call('PTTL', KEYS[1]) < 0 then redis.call('PEXPIRE', KEYS[1], ARGV[1]) end return c\";(async()=>{await ready();const k='ratelimit:probe:'+Date.now();const pong=await c.ping();const a=await c.eval(s,1,k,'10000');const b=await c.eval(s,1,k,'10000');const ttl=await c.pttl(k);await c.del(k);console.log(JSON.stringify({pong,first:a,second:b,ttl}));await c.quit();if(pong!=='PONG'||a!==1||b!==2||ttl<=0){console.error('GATE FAILED');process.exit(1)}console.log('GATE OK')})().catch(e=>{console.error('GATE FAILED',e.message);process.exit(1)})"]}]}
```

```bash
aws ecs run-task --region eu-central-1 --cluster acme-staging \
  --task-definition acme-dbtools-staging --launch-type FARGATE \
  --network-configuration "$NET" \
  --overrides file://valkey-probe.json
```

Read the log stream the same way as any other dbtools task. Expected:

```
{"pong":"PONG","first":1,"second":2,"ttl":<positive, <=10000>}
GATE OK
```

That is the whole contract in four values: the socket completed TLS and the
RESP handshake (`PONG`), `EVAL` executes server-side Lua at all, `INCR` is
shared and monotonic across two calls on one key (`1` then `2` — this is the
cross-task counter), and the script armed a TTL so the bucket expires instead
of wedging.

The probe deletes its own key. It uses the real `ratelimit:` prefix on purpose,
so if it ever leaves one behind it is visible in the same keyspace the app uses
rather than hidden under a probe-only namespace.

Two details of the probe are deliberate rather than incidental, and both mirror
the store:

- It carries the same options — `enableOfflineQueue: false`,
  `maxRetriesPerRequest: 1`, `tls: { servername }` — so a green run is evidence
  about the client the app actually constructs, not about a friendlier one.
- It **waits for `ready`** before the first command, with its own 15 s
  deadline. `enableOfflineQueue: false` rejects anything issued during the
  handshake ("Stream isn't writeable"), so without the wait the probe would
  fail on its own PING and report a healthy cache as broken. The deadline is
  the probe's version of `waitForReady`: ioredis' `connectTimeout` is cleared
  at `secureConnect` and `commandTimeout` is not armed until a command is sent,
  so an endpoint that finishes TLS and then goes silent is bounded by nothing
  else. If that is what happened, the message says so.

**Reading a failure** — each one has a different fix, and only the first is a
code change:

| Output | Meaning | Fix |
|---|---|---|
| `MOVED …` / `ASK …` / `CLUSTERDOWN …` | The endpoint **is** cluster-mode; the standalone constructor is wrong. The app logs a one-off `CLUSTER-MODE ENDPOINT` banner for exactly this. | Switch `createIORedisClient()` to `new Redis.Cluster([{ host, port }], { redisOptions: { tls: { servername } } })`. The EVAL declares one key, so the script is already cluster-safe. |
| TLS/handshake error, or a hang before `PONG` | SNI or certificate. Both the store and the probe pass `tls: { servername: <host> }`, so they agree for any DNS endpoint — which the ElastiCache endpoint always is. (The store additionally omits SNI for an IP literal, per RFC 6066; the probe does not bother, since it can never see one here.) | Compare the certificate the endpoint presents: `openssl s_client -connect <host>:6379 -servername <host>` from inside the VPC. |
| `connect ETIMEDOUT` | Port or security group. | The Valkey group admits **6379 from the app security group only**. Check the task ran with `sg-…` = `terraform output app_security_group_id`, and that the URL's port is 6379 — the reader endpoint is 6380 and is deliberately closed (`terraform/modules/valkey/outputs.tf`). |
| `NOAUTH` / `WRONGPASS` | The cache grew an auth requirement. | The URL carries no credentials today; add them to `VALKEY_URL` and to the probe. |

After a green run, the app-side confirmation is that the banner does **not**
appear: `aws logs filter-log-events` for `CLUSTER-MODE ENDPOINT` over the
service log group returns nothing. That string is printed once per process, at
`console.error`, and is not subject to the store's error-log throttle — so its
absence over a window in which the limiter was exercised is meaningful.

## Point-in-time restore

Rehearsed on 2026-08-27; it took about **11 minutes** from API call to
`available`. The restore creates a NEW instance and never touches the source.

```bash
export AWS_PROFILE=acme-staging-tf
aws rds restore-db-instance-to-point-in-time --region eu-central-1 \
  --source-db-instance-identifier acme-staging \
  --target-db-instance-identifier acme-staging-pitr-drill \
  --use-latest-restorable-time \
  --db-subnet-group-name acme-staging \
  --vpc-security-group-ids <db-sg-id> \
  --db-parameter-group-name acme-staging-postgres17 \
  --db-instance-class db.t4g.micro --no-publicly-accessible --no-multi-az \
  --tags Key=Environment,Value=staging Key=Project,Value=acme Key=Owner,Value=platform-team
```

Subnet group, security group and parameter group have to be passed explicitly —
without them the restore lands in the default VPC, which does not exist in this
account, or without `rds.force_ssl`.

Verify the restored instance the same way as any other: register a task
definition whose `PGHOST` points at the new endpoint and run
`check-migration-preflight.js` against it. The drill on 2026-08-27 reported 121
migrations, 109 tables with RLS and the kill switch off — identical to the
source.

Then remove it, or it keeps costing:

```bash
aws rds delete-db-instance --region eu-central-1 \
  --db-instance-identifier acme-staging-pitr-drill \
  --skip-final-snapshot --delete-automated-backups
```

**A real recovery differs in one step:** do not delete the restored instance —
repoint the application at it (or rename the instances) once the data has been
checked. Renaming is the faster path and keeps the endpoint stable for
everything that hardcodes it.

## Turning staging off

`terraform destroy` in `terraform/staging/env` removes the network, the
database and the tasks (assessment §9.3 — the idle-staging lever). It leaves
`terraform/staging/platform` untouched: registry, CI trust anchors and the ECS
roles survive, so the next `apply` does not have to rebuild the pipeline. The
database is destroyed with it — staging carries seed and synthetic data only,
which is the reason that is acceptable.

## The web service

`https://app-staging.example.com` — one ECS Express Mode task, image
`staging-<sha>`, health check `/api/health`.

A deploy is a Terraform change, not a mutable tag:

```bash
export AWS_PROFILE=acme-staging-tf
terraform -chdir=terraform/staging/env apply -var web_image_tag=staging-<sha>
```

Roll back by applying the previous tag — rehearsed on 2026-08-27, the service
kept answering 200 throughout.

### Two things about this ALB that Terraform does not own

Express Mode creates the load balancer, so these were set with the CLI and will
NOT come back from a `terraform apply`. Check them after anything that recreates
the service:

```bash
LB=$(aws elbv2 describe-load-balancers --region eu-central-1 --query 'LoadBalancers[0].LoadBalancerArn' --output text)

# 1. Idle timeout. The default is 60 s; run-daily budgets 300 s, so a long job
#    would have its connection cut mid-flight.
aws elbv2 describe-load-balancer-attributes --region eu-central-1 --load-balancer-arn "$LB"   --query "Attributes[?Key=='idle_timeout.timeout_seconds']"
# expected: 350

# 2. The custom hostname. Express writes ONE listener rule matching its own
#    ka-….on.aws host; everything else hits a 404 fixed-response default.
#    app-staging.example.com belongs in THAT rule's host-header condition, not in
#    a second rule — Express shifts weights between two target groups on every
#    deploy, and a separate rule would not follow.
aws elbv2 describe-rules --region eu-central-1 --listener-arn "$LISTENER"   --query 'Rules[?Priority!=`default`].Conditions[0].HostHeaderConfig.Values'
# expected: both the ka-….on.aws name and app-staging.example.com
```

### Why the domain is not staging.app.example.com

`app.example.com` is a CNAME to `abc123def456.vercel-dns-017.com`, and that
name publishes CAA records naming sectigo, pki.goog, globalsign and
letsencrypt. A CAA lookup chases aliases (RFC 8659 §3 defines the Relevant RRset
via the RFC 1034 lookup algorithm, "in particular, chasing aliases") and then
climbs the tree, so ACM is forbidden from issuing for **anything** under
`app.example.com` and fails with `CAA_ERROR` — which looks exactly like a wrong
DNS entry and is not one. `app-staging.example.com` is a sibling and inherits
from `example.com`, which publishes no CAA at all.

**The property tag is what makes this a blocker — not the CA names.** Measured
2026-08-28 via `dns.google/resolve`, all four Vercel records are `0 issue`
tags, and RFC 8659 §4.2 makes an `issue` tag restrict ordinary, non-wildcard
issuance. ACM is authorized only by `amazon.com`, `amazontrust.com`,
`awstrust.com` or `amazonaws.com` (ACM user guide, "Certification Authority
Authorization (CAA) problems"), none of which appear there.

Do not generalise the finding to "a CAA record blocks ACM". A set of only
`issuewild` tags does **not** block a non-wildcard certificate — RFC 8659 §4.3:
*"Each issuewild Property MUST be ignored when processing a request for an FQDN
that is not a Wildcard Domain Name."* That distinction decides the production
cutover; see §11.2 of `docs/architecture/aws-migration-assessment.md`.

DNS lives at All-Inkl (`ns5/ns2.registrar.example`), so both the ACM validation
record and the service CNAME are entered by hand there. `terraform output
dns_records_to_create` prints exactly what to enter.

### Deploying a new image

1. Push to the branch; `.github/workflows/ecr-publish-staging.yml` builds and
   publishes `staging-<sha>`, `-migrate` and `-dbtools`.
2. `NEXT_PUBLIC_APP_URL` is baked into the client bundle at build time from the
   `staging` GitHub environment variable. Changing the hostname therefore needs
   a REBUILD, not just a Terraform change.
3. Migrations first (`acme-migrate-staging`), then the service.

### The dbtools task definition goes stale, and it fails as silence

`aws ecs run-task --task-definition acme-dbtools-staging` always takes the
LATEST ACTIVE revision, and that revision is usually NOT the one Terraform
owns: the variable's own description says later revisions are registered by
whoever runs the gates, so hand-registered revisions outrank it. On
2026-08-28 the live revision (4) still pinned
`staging-47b0c4b7...-dbtools`, an image the ECR lifecycle rule had long since
pruned - it keeps the last 20 `staging-*` images and one commit publishes
three, so roughly six commits of depth.

What that looks like when you hit it, and why it misleads:

```
lastStatus: PENDING ... PENDING ... DEPROVISIONING ... STOPPED
log stream: empty
```

Nothing in the log group, no container exit code, and about two minutes of
PENDING first. It reads exactly like "the probe ran and printed nothing". The
real reason only appears in the task description:

```bash
aws ecs describe-tasks --cluster acme-staging --tasks <id>   --region eu-central-1 --query 'tasks[0].stoppedReason' --output text
# CannotPullContainerError: ... :staging-<old-sha>-dbtools: not found
```

**Check the image before blaming the probe:**

```bash
aws ecs describe-task-definition --task-definition acme-dbtools-staging   --region eu-central-1   --query 'taskDefinition.{rev:revision,image:containerDefinitions[0].image}'
```

If the tag is not the sha the service is running, register a revision that is -
or pass all three tags on the apply that moved the service, which is what keeps
them in step:

```bash
terraform apply -var web_image_tag=staging-$SHA                 -var migrate_image_tag=staging-$SHA-migrate                 -var dbtools_image_tag=staging-$SHA-dbtools
```

Note the trap inside the trap: passing the variable does NOT help while a newer
hand-registered revision exists, because `run-task` without an explicit
`:<revision>` still picks that one. Either register the new revision by hand
too, or address the Terraform-owned one explicitly.

### Verifying the two-task criteria

Assessment §11.2 phase 5 asks for three things about running two tasks. One of
them, as literally worded — *"the same page returns the same ISR state on
both"* — has no subject in this tree: there is no page with
`export const revalidate`. The only `export const revalidate` in the repo sits
in `src/app/api/announcements/public/active/route.ts` **next to**
`dynamic = 'force-dynamic'`, which disables the route cache outright.

Do not add a `revalidate` page to make that sentence true. The shared
`cacheHandler` is not idle — it serves every `unstable_cache`, including
`src/lib/permission-cache.ts` on the authorization path — and *that* is what is
worth verifying. The three checks below are the executable replacement, with
the one honest gap stated where it falls.

**Preconditions.**

- `task_count` in the `module "web"` block of `terraform/staging/env/main.tf`
  is `1`. Raise it to `2` and apply. Read the `RLS_AUTOWRAP` comment in the same
  file first: the per-query wrap pins one pooled connection per query, and its
  own note says to revisit it together with `RLS_REQUEST_TX` before the task
  count goes above 1. Put it back to `1` afterwards.
- Both tasks must answer `"rateLimitStore": "ok"` before check 3, or check 3
  is measuring the in-memory fallback rather than the shared store.

```bash
export AWS_PROFILE=acme-staging-tf
BASE=https://app-staging.example.com
```

#### 1 · Two distinct tasks answer — provable today

`/api/health` returns the last segment of the task ARN both as `taskId` in the
body and as the `X-Acme-Task` response header.

```bash
for i in $(seq 1 30); do
  curl -sSI "$BASE/api/health" | tr -d '\r' | awk 'tolower($1)=="x-acme-task:"{print $2}'
done | sort | uniq -c
# expect: 2 distinct ids, both with a non-trivial count (the ALB round-robins)
```

Also compare `version` and `rateLimitStore` across the ids — same run, one
request each:

```bash
for i in $(seq 1 30); do
  curl -sS "$BASE/api/health" | jq -c '{taskId, version, rateLimitBackend, rateLimitStore}'
done | sort -u
# expect: exactly 2 lines, differing ONLY in taskId
```

That is not cosmetic. `version` is `CACHE_KEY_PREFIX`, which
`terraform/staging/env/main.tf` sets to `var.web_image_tag`, and
`cache-handler.js` uses the same value as its Valkey key namespace. Two tasks
reporting the same `version` **and** `rateLimitStore: "ok"` is a direct
statement that both are talking to one Valkey under one cache namespace.

#### 2 · A value written through the cache handler on one task is readable on the other — partly provable, gap stated

What can be shown end to end today is that the handler really uses the shared
store, and that nothing task-private sits in front of it beyond a bounded
window:

```bash
# The namespace both tasks reported above.
NS=$(curl -sS "$BASE/api/health" | jq -r .version)
VALKEY=$(terraform -chdir=terraform/staging/env output -raw valkey_url)
NET='awsvpcConfiguration={subnets=[subnet-0aaaaaaaaaaaaaaaa,subnet-0bbbbbbbbbbbbbbbb],securityGroups=[sg-0aaaaaaaaaaaaaaaa],assignPublicIp=ENABLED}'

# Drive some cached reads first (any authenticated page exercising unstable_cache),
# then look at the keyspace from INSIDE the VPC — Valkey accepts the app SG only.
# The dbtools image is FROM deps, so it carries node_modules/ioredis.
aws ecs run-task --cluster acme-staging --launch-type FARGATE \
  --task-definition acme-dbtools-staging --network-configuration "$NET" \
  --overrides "{\"containerOverrides\":[{\"name\":\"dbtools\",
    \"environment\":[{\"name\":\"VALKEY_URL\",\"value\":\"$VALKEY\"},
                     {\"name\":\"NS\",\"value\":\"$NS\"}],
    \"command\":[\"node\",\"-e\",
      \"const R=require('ioredis');const c=new R(process.env.VALKEY_URL);
       c.scan(0,'MATCH','kzisr:'+process.env.NS+':*','COUNT',500)
        .then(([,k])=>{console.log(k.length,'keys');console.log(k.slice(0,20).join('\\n'))})
        .finally(()=>c.quit())\"]}]}"
# read the result in the /acme/staging/migrate log group, stream prefix dbtools
```

- A non-empty `kzisr:<version>:e:*` set proves the handler writes entries to
  the shared store under the namespace both tasks reported.
- `DEL` one of those keys and drive the same request again; the key
  reappearing proves the read path consults Valkey rather than a private copy.
- The only per-task layer left is the handler's own L1, whose staleness bound
  is `CACHE_L1_TTL_MS` (default 3000 ms). Setting `CACHE_L1_TTL_MS=0` in
  `extra_environment` for the duration of the check removes even that, which is
  what makes "written on A, read on B" exact rather than eventually consistent.

**The gap, named rather than papered over.** None of this attributes a
particular cached *read* to a particular task, because `X-Acme-Task` is
emitted by `/api/health` and by nothing else — and the tasks cannot be
addressed directly either: the app security group carries no ingress rule of
its own (`terraform/modules/network/main.tf`), so the ALB is the only way in.
So the claim this check supports is "both tasks share one store and one
namespace, and the only task-private layer is a bounded L1", not "this
response was served from an entry the other task wrote". Closing it means
emitting `X-Acme-Task` on every response from `src/middleware.ts` plus a
shared resolver module — see the docblock in `src/app/api/health/route.ts`.
That is not done.

#### 3 · A rate limit counts across both tasks — provable today, no attribution needed

`adminLoginRateLimiter` is 10 attempts per 60 s keyed by client IP
(`src/lib/rate-limit.ts`), and `src/app/api/admin/auth/login/route.ts` calls it
**before** CSRF and Turnstile — so a bare POST with no token still consumes the
bucket and never reaches authentication. The limiter also resets on a
*successful* login, which a token-less POST cannot produce.

The discriminator does not need to know which task served which request:

- shared store ⇒ the first 429 lands at request **11**, or within a request or
  two of it if a mirror round trip is still in flight;
- per-task counters over two tasks ⇒ the earliest possible 429 is request
  **21**.

```bash
for i in $(seq 1 24); do
  printf '%s %s\n' "$i" "$(curl -sS -o /dev/null -w '%{http_code}' \
    -X POST -H 'content-type: application/json' \
    -d '{"email":"ratelimit-probe@example.invalid","password":"x"}' \
    "$BASE/api/admin/auth/login")"
done
# expect: the first 429 at index 11 (index <= 15 ⇒ shared). A first 429 at 21
# means each task is counting on its own and RATE_LIMIT_BACKEND/VALKEY_URL did
# not take effect.
```

Why the fuzz is legitimate rather than a hedge: the store's `get`/`set` are
synchronous against a local snapshot and mirror to Valkey in the background
(`src/lib/rate-limit-store-valkey.ts`), so a task learns the cross-task total on
its *next* request. The convergence is one round trip, and the gap between 11
and 21 is far wider than that.

Staging only. It trips a real security limiter and emits auth-anomaly reports;
the bucket clears itself after 60 s.
