# 07 — platform adapters (phase 5)

Build **exactly what step 0's signed-off inventory found**, and nothing else. This is where
scope creep is cheapest to start and most expensive to finish: every adapter is a
behavioural change to a running application, not infrastructure you can destroy.

Each adapter below is **contract · trap · gate**. `gotchas.md` §E carries the one-line
symptoms; this page carries the reasoning behind them.

---

## Uploads → object storage

**Contract.** A private bucket, read only through the CDN over an origin access control (the
CDN signs each origin request; the bucket policy accepts exactly one distribution ARN).
Public access blocked; ACLs off entirely (`BucketOwnerEnforced`, so a future
`ACL: public-read` is *refused by the store* instead of quietly publishing a photo);
versioning on with a lifecycle rule expiring noncurrent versions. The identity that writes is
the **task role** (the application process), not the execution role (the agent's identity,
which lives in the platform layer and survives an `env/` destroy).

**Stored URLs stay relative** — `/uploads/<key>` — with the CDN routing `/uploads/*` to the
bucket and everything else to the app. One decision, three payoffs: no new `NEXT_PUBLIC_*`
(which bakes at build time and forces one image per domain), no CSP change (`img-src 'self'`
already covers same-origin), and **every relative URL already in the database keeps working**.

**The traps.**

- **Keys carry a timestamp AND a uuid.** The uuid is the load-bearing half. Millisecond
  time alone collides, and a collision under `Cache-Control: public, max-age=31536000,
  immutable` means a year of CDN copies of the wrong bytes behind a row that points at
  them. Nothing in the module can check this — the key is built by the caller — so the rule
  lives in the module header, which is the only place it exists.
- **A per-caller `fallback` keeps the branch deployable on the old platform.** While the
  bucket variable is unset each caller keeps its pre-migration behaviour, so this work ships
  long before the cutover.
- **The fallback choice decides whether a file survives the cutover.** One caller here fell
  back to the old platform's blob store and *returns the absolute blob URL* — correct, and
  why pre-cutover rows keep rendering. But the restored database then still points at the
  old platform for those files, and switching it off makes them 404. That collision is a
  phase 6 decision (`08-cutover.md`); the adapter *creates* it.
- **Refuse unsafe keys by throwing** (server-derived keys, so a violation is a programming
  error), and **construct the storage client lazily**, or every environment that merely
  imports an upload route builds one.

**Gate.** Upload through each caller; confirm the object lands under the expected key, the
stored column holds the relative form, and it fetches back through the CDN with the right
MIME type. This project's check: seven pre-existing uploads, 200, correct MIME.

---

## Rate limiter → shared store

**Contract.** One store behind the limiter interface, one connection, TLS (a serverless
cache has no plaintext port — the `rediss://` scheme is what turns TLS on in the client, and
a `redis://` URL against that endpoint simply hangs).

**Two findings that generalise beyond this codebase.**

1. **All 36 limiters shared one keyspace.** Two different limiters checking the same client
   IP computed the *same key*, so unrelated limiters throttled each other. Namespace keys
   per limiter. Invisible at one task, invisible in tests; it surfaces as a support ticket
   about an unrelated feature.
2. **`limit + (tasks − 1)` holds only for spaced traffic.** The store's `get`/`set` are
   synchronous against a local snapshot and mirror to the shared store in the background, so
   a task learns the cross-task total on its *next* request. Under a burst — which is what
   credential stuffing is — the bound is `limit × tasks`. **The authoritative path must be
   enforced on the request it decides:** add an authoritative async check at the
   secret-guessing routes, and leave the synchronous interface untouched everywhere else.

**Gate.** Acceptance check 3, plus the capability probe.

---

## ISR / cache handler → shared store

**Contract.** A handler class the framework loads by name from its config, storing entries in
the same shared store. It **must never be the reason a build or a request fails**: the config
names it statically, so it loads during the build, in CI, in every unit test and in local dev
— all places where the store URL does not exist. With no URL it degrades to a bounded, TTL'd
in-process Map; a connection or command error degrades the same way for that one call,
logged (throttled), never rethrown.

- **Namespace on the image tag**, not the framework's build id (not reliably set inside a
  handler). Set the same tag as `CACHE_KEY_PREFIX`; the health route reports it as
  `version`, so "both tasks report the same version" states that both are on one namespace.
- **Keep the client `require` static and top-level.** Build tracing is what pulls the client
  library into the standalone output the runtime image copies. Making it lazy silently
  strips it from the image and turns the first production rate-limit check into
  `MODULE_NOT_FOUND`.
- **An L1 in front of the shared store** is worth it, and its TTL *is* the cross-task
  staleness bound you buy. Make it settable to 0 so a verification run can remove it.
- Encode Buffers explicitly; plain JSON turns them into objects that never become Buffers.

**The trap that cost a defect — CROSSSLOT.** The handler reads tag markers with one `MGET` —
the app's **only** multi-key call. Against a cluster-mode serverless cache that answers
`CROSSSLOT`, so every task fell back to its in-process store, tag invalidation never crossed
tasks, and an entry with no revalidate stayed wrong up to the 7-day cap. The symptom was
*"I saved it but only some requests see it."*

The lesson is not about hash tags: **ask the multi-key question of EVERY call site, not the
one you thought of.** The earlier phase asked it of the rate limiter — whose operations are
all single-key — passed, and never asked it of the cache handler. Rule 4.

**Gate.** Acceptance checks 1 and 2.

---

## X-Forwarded-For behind a CDN

**Contract.** The client-IP helper takes the **last** XFF entry. Correct behind a bare load
balancer. **Wrong behind a CDN**, where that entry is the edge IP — so every client of one
edge shares a single rate-limit bucket and a single audit IP.

Express it as one fact, not two settings: the hop count and the "trust the CDN's viewer
header" flag both derive from the single "CDN is in front" flag and are written together,
never apart. `hops = 1` with the trust flag still false is the combination to never ship: at
one hop a two-entry XFF that a *client* wrote is indistinguishable from a chain two of your
proxies appended. **The coupling with the cost lever:** "skip the shared cache to save
$7/month" is not combinable with putting a CDN in front while the app takes the last XFF
entry (`01-decision-tree.md` has the full coupling) — the cost lever silently becomes a
security regression. Fix the parsing **before** the CDN goes live. And the trust flag stays
off until the origin is locked (phase 6): Terraform owns only the header the CDN adds; the
security group, listener and listener rule belong to the managed service.

**Gate.** Send a forged header from outside and prove the edge overwrote it rather than
passing it through — this is the whole trust question, and it is one request:

```bash
curl -s -H 'X-Forwarded-For: 1.2.3.4' -H 'CloudFront-Viewer-Address: 1.2.3.4:1'   https://<host>/api/health | jq -r '.clientIp // .ip'
```

Pass: **your real address, never `1.2.3.4`.** If the forged value comes back, the helper is
still trusting client input and the rate-limit key is attacker-chosen.

Then assert the pair can never drift apart — grep the applied task definition for both
values and confirm they agree with the single flag that produced them. A `hops` value with
no matching trust flag is the one combination to never ship, and nothing else detects it.

## `waitUntil` → an explicit await or a queue

Off-platform the platform SDK's `waitUntil` is a **silent no-op**. Six call sites here; the
symptom was verification and approval mails that never arrived, with no error anywhere.
Wrap it: use the platform helper on-platform, otherwise let the promise run on with a
`.catch()` — which a long-lived Node process can do and a per-request serverless function
cannot. That asymmetry is the whole reason the API existed.

**Gate.** The failure mode is silence, so the gate has to be an observation, not a log
grep: trigger one of the call sites end to end on the new platform — the cheapest is
usually a password reset to an address you control — and **confirm the side effect
actually happened** (the mail arrived, the row was written). Do this for one call site per
*kind* of work the wrapper defers, not for all six. An absent error proves nothing here;
that is exactly how it was missed the first time.

## Crons → a scheduler

**Six schedules, not twenty-one.** The daily job is a **dispatcher** fanning out to sixteen
sub-jobs inside one request: one task launch instead of sixteen, and it keeps ordering
constraints the scheduler cannot express — here, a raw purge that must not run before the
rollup that reads those rows.

| Rule | Why |
|---|---|
| `flexible_time_window = OFF` | These jobs document their own clock. The daily job reports its schedule as `0 3 * * *` to a cron monitor, and a 15-minute jitter makes that report a lie |
| **Six fields, Sunday = 1**, timezone UTC | Not Unix cron. A Unix expression pasted in unconverted lands on the wrong day with nothing to notice it. Carry **both** forms in the variable and validate the field count. A local timezone would move every job twice a year |
| `maximum_event_age = 3600` | Retries only re-attempt the RunTask *call*. One hour rather than the 24-hour default: a daily job re-launched the following evening is worse than one skipped and alarmed on |
| Confused-deputy conditions | `SourceAccount`, and `SourceArn` = the **schedule group** ARN. A schedule-shaped ARN does not merely over-restrict — the scheduler cannot assume the role at all and schedule creation fails during the apply |

**Why not an API-destination target**, which needs no container at all: API destinations
impose a hard **five-second** client-execution timeout on the endpoint, and the daily
dispatcher budgets 300 s. Every invocation would time out and then be retried up to 185
times against a job that was still running.

**Two alarms, neither redundant.** The scheduler considers a schedule *delivered* the moment
RunTask accepts it, so a task that exits 1 is invisible to every scheduler metric — and the
dispatcher answers HTTP **200** with a `summary.failed` count rather than an error status,
so a night where all sixteen jobs failed looks identical to a clean one. So: a **log metric
filter** on a literal failure token the runner prints (`[run-cron-job] FAILED`) for "the job
ran and failed", and **`TargetErrorCount`** on the schedule group for "nothing started at
all". The runner turns a bad answer into an exit code: 0 for 2xx with no failed sub-job, 1
for non-2xx / timeout / `summary.failed > 0`, 2 for misconfiguration with **no request
made**. Its HTTP timeout (340 s) sits below the load balancer's 350 s idle timeout, so the
client gives up first.

**Prove the filter pattern instead of waiting for an incident.** A filter pattern is a
literal substring match over the raw line, and `[` / `]` are meaningful in the
space-delimited form — so it could plausibly match nothing and leave the alarm permanently
in OK:

```bash
aws logs test-metric-filter --filter-pattern '"[run-cron-job] FAILED"' \
  --log-event-messages \
  '[run-cron-job] FAILED {"job":"db-role-check","ok":false,"httpStatus":401}' \
  '[run-cron-job] OK {"job":"db-role-check","ok":true,"httpStatus":200}'
```

Result here: one match, `eventNumber: 1`. The OK line does not match. Set `default_value = 0`
on the metric transformation **and** `treat_missing_data = "notBreaching"` on the alarm — the
first gives a zero datapoint when the group saw traffic but no failure, the second covers
periods where the group was silent entirely. Then prove one schedule without waiting for the
clock: list the schedules, read one back with its expression and override, fire one *now*
with the same overrides the schedule uses, and read the job's own log line. Print those four
commands from an output.

---

## The `EMAIL_PROVIDER` class — a transport that defaults to `console`

The mail module defaults its transport to `console` when the variable is unset. It was set
**nowhere** in this tree. On the new platform the environment starts, `/api/health` stays
green, and **every invitation, password reset and RSVP mail is written to a log line instead
of being sent.** Uploading the provider's API key does not change it. It affected staging
and would have affected production from the first minute.

The fix is the shape, not the value: **derive the transport from whether the key is
present**, so it flips in the same apply that injects the credential and can never be on
without it — `EMAIL_PROVIDER = contains(var.optional_secret_names, "RESEND_API_KEY") ?
"resend" : "console"`. Then go looking for the class: `?? 'console'`, `|| 'noop'`,
`'dry-run'`, `'memory'` — any default that makes a side-effecting integration silently inert.

**Gate.** Deriving the transport is not proof that it sends. Send one real message through
the deployed service and confirm it arrives at a real inbox, then confirm the negative:

```bash
# the transport the running task actually resolved
aws ecs describe-task-definition --task-definition <family>   --query "taskDefinition.containerDefinitions[0].environment[?name=='EMAIL_PROVIDER'].value"   --output text
```

Pass: the provider's name, **not** `console`, **and** a message that arrived. Either half
alone is the defect: a correct variable with a wrong key sends nothing, and a delivered
test with the variable unset means you tested something other than the deployed path.

## Acceptance — the two-task criteria

**Preconditions, and the order is the point.** The gate that *unlocks* two tasks is the
**capability probe alone** — check 4 below. It runs from the tools task family inside the
VPC, exercises the real server-side script against a throwaway key, and needs **no second
task**. Run it first, at one task.

Only when it is green do you raise the count to 2 and apply. Checks 1–3 are then
*confirmations after the raise*, not preconditions for it — checks 1 and 3 are meaningless
at one task by construction. Reading them as preconditions makes this phase circular; that
is the trap.

After the raise: both tasks must answer `"rateLimitStore": "ok"` before the counter check,
or it measures the in-memory fallback.
Read your database layer's connection-pinning note first — a per-query wrap pins one pooled
connection per query, and that arithmetic changes at two tasks.

**1 · Two distinct tasks answer — provable.** Loop 30 requests at `/api/health` and
`sort -u` on `{taskId, version, rateLimitBackend, rateLimitStore}`: expect exactly **2
lines, differing ONLY in `taskId`**. Not cosmetic — `version` is the cache namespace, so two
tasks reporting the same `version` **and** `rateLimitStore: "ok"` states that both talk to
one store under one namespace.

**2 · A value written on one task is readable on the other — partly provable, gap stated.**
Rule 5 in practice. **The criterion as originally worded — "the same page returns the same
ISR state on both" — had no subject in this codebase:** there is no page with `export const
revalidate`, and the tree's only one sits next to `dynamic = 'force-dynamic'`, which disables
the route cache outright. The honest response was to say so, **refuse to add a page purely to
satisfy the sentence**, and redirect the check at what the shared cache actually serves —
every `unstable_cache`, including the permission cache on the authorization path. The graded
claim that replaced it: scan the keyspace from inside the VPC for `<root>:<version>:*` (a
non-empty set proves the handler writes to the shared store under the namespace both tasks
reported); `DEL` one of those keys and drive the request again (reappearing proves the read
path consults the shared store, not a private copy); set the L1 TTL to 0 for the duration,
removing the only remaining per-task layer.

**The gap, named rather than papered over:** none of this attributes a particular cached
*read* to a particular task — the task id is emitted by the health route and nothing else,
and the tasks cannot be addressed directly, because the app security group carries no ingress
of its own. So the claim is *"both tasks share one store and one namespace, and the only
task-private layer is a bounded L1"*, not *"this response was served from an entry the other
task wrote"*. Closing it means the task header on every response from middleware plus a
shared resolver module. **Not done, and written down as not done.**

**3 · A shared counter — provable, no attribution needed.** Pick a limiter checked **before**
CSRF and any bot check, so a token-less POST still consumes the bucket:

| Store | First refusal at |
|---|---|
| shared | request **N+1** (here 11 of a limit of 10), or within a request or two while a mirror round trip is in flight |
| per-task over 2 tasks | earliest possible **2N+1** (here 21) |

The fuzz is legitimate rather than a hedge: convergence is one round trip and the gap between
11 and 21 is far wider. Non-production only — it trips a real security limiter; the bucket
clears in 60 s. Measured separately on the live two-task deployment: 401 on attempts 1–5,
**429 from 6** with both tasks serving, i.e. `limit`, not `limit × tasks`.

**4 · The capability probe — a real script EVAL, not a ping.** Run it from the dbtools task:
it carries the full dependency tree and runs with the app security group, the only source the
cache admits. Construct the client with **the same options the app's store uses**
(`enableOfflineQueue:false`, `maxRetriesPerRequest:1`, `tls:{servername}`), so a green run is
evidence about the client the app actually builds. **Wait for `ready` with its own 15 s
deadline** — `enableOfflineQueue:false` rejects anything issued during the handshake
("Stream isn't writeable"), so without the wait the probe fails on its own PING and reports a
healthy cache as broken. Four values are the whole contract:

```
{"pong":"PONG","first":1,"second":2,"ttl":<positive, <= the script's window>}
GATE OK
```

TLS and the RESP handshake completed (`PONG`); `EVAL` executes server-side script at all;
`INCR` is shared and monotonic across two calls on one key (`1` then `2` — the cross-task
counter); the script armed a TTL so the bucket expires instead of wedging. Use the app's real
key prefix, so a leftover is visible in the keyspace the app uses.

| Output | Meaning | Fix |
|---|---|---|
| `MOVED …` / `ASK …` / `CLUSTERDOWN …` | The endpoint **is** cluster-mode; the standalone client is wrong | Switch to the cluster constructor. A one-key EVAL is already cluster-safe |
| TLS/handshake error, or a hang before `PONG` | SNI or certificate | `openssl s_client -connect <host>:6379 -servername <host>` from inside the VPC |
| `connect ETIMEDOUT` | Port or security group | The cache admits 6379 from the app group only. The **reader** endpoint is 6380 and is deliberately closed |
| `NOAUTH` / `WRONGPASS` | The cache grew an auth requirement | Add credentials to the URL and to the probe |

Only the first is a code change. After a green run, the app-side confirmation is that a
one-off `CLUSTER-MODE ENDPOINT` banner does **not** appear in the service log group over a
window in which the limiter was exercised. That absence is evidence only because the banner
is printed once per process, at error level, outside the store's log throttle — rule 4.

---

## What this phase does not establish

- **That an ISR page is consistent across tasks.** The criterion had no subject here. What is
  established is one store, one namespace, and a bounded per-task L1.
- **That a cached read came from the other task.** The closing work is named, sized, not done.
- **That CDN viewer headers can be trusted.** The origin is not locked yet, so anyone who
  reaches the load balancer directly can write their own rate-limit key and audit IP.
- **That the schedules fire on their own clock.** You proved one fires *on demand* with the
  same overrides. The first real 03:00 run is still ahead — that is why the alarms exist.
- **That the old platform's cron entries can be deleted.** Not until the replacement is
  registered *and observed firing*. This project deleted them on the belief that something
  else had taken over, and ran with zero background jobs for weeks, in every environment
  including production.
