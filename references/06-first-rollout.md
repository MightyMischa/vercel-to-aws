# 06 — first rollout (phase 4)

What this phase builds: the web service, running **one task**, answering a real request
over HTTPS. Its acceptance criterion is not "it is up" — it is **a rollback you executed**.

---

## One task, min = max = 1

Set `min_task_count = max_task_count = 1` and do not raise it until phase 5's shared-store
gate is green. With a single task the in-memory rate limiter, the per-process incremental
cache and any singleton probe your middleware runs are **correct behaviour**, not hidden
bugs. They become bugs the moment a second task exists, and they become *quiet* bugs — see
`ordering.md`, "the shared-store gate is green → raise the task count above 1".

The scaling block is still required by the schema even when min equals max. Give it a
metric and a target that can never fire.

## What the managed service resource buys, and what it costs

One resource brings its own load balancer, HTTPS endpoint, target group, security groups,
scaling and logging. Against roughly 200 lines of balancer, listener, target group,
scaling policy and health-check plumbing for a service with one container, that is the
whole reason to use it.

What you give up is **control over the things it owns**:

- it does not export the load balancer or its security group, so Terraform cannot address
  them;
- the target group's health-check interval, timeout and thresholds are **not attributes**.
  You configure the *path* and inherit the defaults for everything else;
- three settings therefore live outside Terraform entirely (below), and **none of them
  comes back from an apply**.

Decide with open eyes. If your service needs a non-default health-check cadence, or
several listener rules, you are choosing the 200 lines.

---

## The probe design — the centrepiece of this phase

**Liveness and readiness are two endpoints and must never merge.** This is rule 3, and
this is where you build it.

### Liveness touches nothing

`/api/health/live` returns `{status:'ok'}` and reads no database, no cache, no auth, no
tenant context. A liveness check that depends on the database makes the orchestrator
restart healthy tasks *during a database incident* and turns an outage into a restart
storm. Mark it `force-dynamic` so the handler actually runs per request — a prerendered
static 200 says nothing about the event loop.

### Readiness is what the load balancer checks

`/api/health` probes the stateful dependencies and is the path you hand to the service
resource. A task that cannot reach its database must stop receiving traffic.

**A degraded shared cache reports 200, never 503.** The limiter falls back to per-task
counters when the remote store is unreachable; that is a degradation, not an inability to
serve. Answering 503 there brings the same restart storm back through another door. Report
it as a field (`rateLimitStore: 'fail'`) with a 200.

### Latency is the other half of the argument, and it is the half everyone skips

Reporting a degraded field with a 200 only protects the task **if the handler answers**. A
probe that hangs is indistinguishable from a dead task.

| Number | Value | Where it comes from |
|---|---|---|
| Health-check interval | 30 s | managed target group default |
| Health-check **timeout** | **5 s** | managed target group default — the number to beat |
| Unhealthy threshold | 2 consecutive failures | default. Two misses and the task is replaced |
| Your budget per probe | **2000 ms** | chosen against the 5 s, leaving 3 s for TLS, the event loop and a tighter managed default than the documented one |
| Connection-pool timeout | ~10 s | **twice the health-check timeout** |

That last row is the incident. Before the budgets, the database probe was an unbounded
`SELECT 1`: against a saturated pool it waits `pool_timeout`, which is ten seconds by
default. **A slow dependency, not a dead one, was enough to take healthy tasks out of
service.**

So: bound every probe, and **run them concurrently**, so the handler's worst case is one
budget rather than their sum.

```ts
const [db, rateLimitStore, taskId] = await Promise.all([
  withBudget(checkDb(), PROBE_BUDGET_MS, 'db', 'fail'),
  withBudget(checkRateLimitStore(backend), PROBE_BUDGET_MS, 'rate-limit-store', 'fail'),
  resolveTaskIdentity(),
])
```

Four rules the guard itself has to obey:

- it **resolves** to a fallback value rather than rejecting, so one slow dependency
  degrades its own field and nothing else;
- every probe catches its own errors, so `work` never rejects. No blanket `.catch` on the
  race — that turns a genuine bug into a silent `'ok'`;
- `unref()` the timer. A guard on a request path must never hold the process open;
- a timed-out database probe **is** a failed one. Answering 503 in 2 s is strictly better
  than letting the target group time out at 5 s and reach the same verdict with the
  request still hanging.

### The probe must mirror the app's real backend resolution, fallbacks included

The readiness route originally hard-coded one cache vendor. On a deployment running a
different `RATE_LIMIT_BACKEND` it reported `redis: "disabled"` whether that backend was
healthy, dead or misconfigured — **it was reporting on a backend the app was not using.**

So the route resolves the backend through a function that mirrors the store factory
exactly, **including its fallbacks**: a backend named in the env var whose credentials are
absent resolves to `memory`, because that is what the limiter actually ends up using.

And probe the **capability**, not the socket. Run the limiter's own script (`EVAL`), not a
`PING`. An endpoint can answer `PONG` and refuse `EVAL` — a restrictive ACL, a build
without scripting, a cluster-mode endpoint answering every `EVAL` with `MOVED`. In each of
those a ping-probe reports healthy while the login limiter is silently per-task, which is
precisely the failure the endpoint exists to surface.

### Expose a task id

Read the task ARN's last segment from the runtime metadata endpoint, cache it for the life
of the process, and emit it **both** in the body and as a response header
(`X-<Project>-Task`). Without it nothing in any response says which task served it, and
phase 5's "two tasks" claims are unverifiable behind one load-balancer endpoint.

Budget it separately (300 ms against a link-local address), run it concurrently with the
real probes, skip it entirely off-platform, and **do not cache a failure** — a transient
metadata blip must not pin the task to `'unknown'` for its whole life.

Know what it does *not* prove: the id is emitted by this route only, so an interleaved
loop proves both tasks are in rotation, not which of them served some other path. Say so
where a reader will find it.

Keep the payload's existing key names. Uptime monitors parse them. Add fields next to old
ones; never rename.

---

## The app connects as a least-privilege role, never the master

The master user is a superuser-adjacent role that **bypasses every row-level security
policy**. An application connecting as the master has RLS switched off and no error
anywhere says so.

Create the role from a one-off task (it runs inside the VPC, against a migrated schema),
inject its password from the secret store, and let the entrypoint assemble the URL.

**Which phase creates it, and why the first apply is two applies.** Phase 3 delivers the
role *when you build the environments in phase order*, one at a time, because its one-off
task families exist before any web service does. That is the staging story. A **fresh
production account is different**: you apply an `env/` root that creates the task
definitions *and* the web service in the same graph, so on the first apply the service
comes up against a database with no migrations and no role, the readiness probe answers
503 forever, and the apply never converges.

So the first apply of a fresh environment is deliberately **two applies** — a `-target`ed
one that builds only what the one-off tasks need, then the migrations and the role, then
the full apply. `ordering.md` carries the exact `-target` list and the reason each entry
is on it. If you built this environment incrementally in phase order, you will not hit
this; if you stood it up in one go, you will hit it on the first try.

---

## The certificate, and the CAA analysis

You will hit this if the name you want is currently a CNAME to your old platform.

**A CAA lookup chases aliases** (RFC 8659 §3 defines the Relevant RRset via the RFC 1034
lookup algorithm, "in particular, chasing aliases") and then climbs the tree. So the CAA
set that applies to `app.<domain>` is the one published by the *Vercel CNAME target*, not
by your zone.

Measured here: that target publishes four `0 issue` records — `pki.goog`, `sectigo.com`,
`letsencrypt.org`, `globalsign.com`. The certificate authority you are asking is
authorised only by `amazon.com`, `amazontrust.com`, `awstrust.com` and `amazonaws.com`.
None of the four. Issuance fails with `CAA_ERROR`, **which looks exactly like a wrong DNS
entry and is not one.**

**The property tag is what makes it a blocker — not the CA names.** RFC 8659 §4.2 makes an
`issue` tag restrict ordinary, non-wildcard issuance. Do **not** generalise this to "a CAA
record blocks issuance": §4.3 is explicit that *"Each issuewild Property MUST be ignored
when processing a request for an FQDN that is not a Wildcard Domain Name."* A set of only
`issuewild` tags does not block a non-wildcard certificate. That distinction is what
decides which escape you take.

**The certificate authority re-checks CAA at renewal, not only at issuance** — the check
runs 45 to 60 days before expiry. So this is not a hurdle to step over and forget:
whatever the name resolves to has to keep authorising your CA for as long as the
certificate is in use.

Three escapes, in the order to consider them:

| # | Escape | Cost |
|---|---|---|
| A | **Move the zone** to the cloud DNS service. The name becomes an ALIAS A record, CAA resolves against a parent that publishes none, and DNS is cut over *after* the certificate exists | No user-visible gap. Longest lead: delegation propagates up to 48 h |
| B | **Replace the CNAME in place** and accept a gap. CAA then chases to the CDN's own name, which authorises your CA | 10–30 min of 403 at the edge between the DNS change and the apply that claims the alias |
| C | **Run on a sibling name** (`app-staging.<domain>` instead of `staging.app.<domain>`), which inherits from a CAA-free parent | Works, and quietly becomes permanent |
| A′ | **Swap the CNAME for A records pointing at the same old platform.** The name stops being a CNAME, so CAA climbs to the CAA-free apex | Zero downtime, measured. Vendor-documented for the apex only — measured, not promised. Rollback is the CNAME back |

A′ is what this project actually executed at the cutover, and it is the only escape with
no user-visible gap that does not need the zone moved first. Its unknown was whether the
old platform would keep serving a name it might consider misconfigured.

**Get the addresses from the old platform's own documentation, not from this page.** Most
PaaS providers publish an apex A record precisely because apex names cannot be CNAMEs —
that published address is the one to use, and it is the reason the escape works at all.
Resolve the CNAME target first and take what it answers:

```bash
dig +short <your-host>.<domain>            # the CNAME target
dig +short A <that-target>                 # the addresses it resolves to
```

Then **prove each address serves your host before you touch DNS** — this is the whole
safety of the manoeuvre, and it costs nothing:

```bash
for ip in <addr1> <addr2> <addr3>; do
  curl -s -o /dev/null \
    -w "$ip %{http_code} ssl_verify_result=%{ssl_verify_result}\n" \
    --resolve "app.<domain>:443:$ip" "https://app.<domain>/api/health/live"
done
```

```powershell
foreach ($ip in '<addr1>','<addr2>','<addr3>') {
  curl.exe -s -o NUL --resolve "app.<domain>:443:$ip" `
    -w "$ip %{http_code} ssl_verify_result=%{ssl_verify_result}`n" `
    "https://app.<domain>/api/health/live"
}
```

Every address must answer **200** with `ssl_verify_result=0` (the chain verified). Here
all three did. It was still done fifteen minutes early with a prepared rollback batch,
because **"measured" is not "guaranteed"** — the vendor documents the apex A record, not
this use of it, and the path can be withdrawn unilaterally. Rollback is one record.

Do **not** declare a second cloud provider alias for the certificate region conditionally.
A provider block cannot be made conditional, so declaring it configures a second provider
on every plan of every unrelated change. Request the certificate out of band and pass its
ARN in as a variable, validated on its region prefix.

---

## The three load-balancer facts Terraform does not own

Set them with the CLI after the first apply, and **re-check them after anything that
recreates the service**.

| # | Fact | Default | Set it to | Because |
|---|---|---|---|---|
| 1 | Idle timeout | **60 s** | 350 s | Your longest job budgets 300 s. A long job would have its connection cut mid-flight |
| 2 | The listener rule | one rule matching the managed `*.on.aws` host; everything else hits a 404 fixed response | **add your hostname to THAT rule's host-header condition** | The service shifts weights between two target groups on every deploy. A *second* rule does not follow the weights |
| 3 | Neither survives | — | — | A `terraform apply` will not restore either. They are silent until a deploy or a recreate |

Fact 2 has a sharp edge in both directions. Behind a CDN you generally do **not** want your
public hostname in that rule, because the CDN sends the *origin's* Host, not the viewer's —
so the rule already matches and nothing manual is needed. But the origin-lockdown step in
phase 6 rewrites that rule, and `modify-rule` **replaces the whole condition list**. Print
the exact command from an output rather than reconstructing it by hand.

---

## Acceptance

```bash
BASE=https://<the-service-endpoint>

curl -s $BASE/api/health          # status ok, db ok, version = the tag you applied
curl -s -o /dev/null -w '%{http_code}\n' $BASE/api/health/live   # 200, and it touched nothing
# a login that succeeds
# one mutating route that writes and reads back
```

Then the criterion that makes this phase real:

> **Apply the previous image tag. Confirm health stayed 200 throughout. Apply the new tag
> again.**

A deploy here is a Terraform variable change, not a mutable tag — which is exactly what
makes the rollback a one-line apply. Rehearsed here: the service kept answering 200 across
both directions. Write the two tags and the observed status into the migration ledger.
"Rollback is documented" is not the criterion. **Executed** is.

---

## What this phase does not establish

- **Anything about a second task.** Every shared-state assumption is still untested,
  because with one task it cannot fail. Do not raise the count here.
- **That uploads, schedulers, the CDN or the shared cache work.** They do not exist yet.
- **That the health endpoint's `taskId` attributes anything.** It identifies the task that
  answered *this route*. No other response carries it.
- **That the custom hostname works.** Until the certificate exists and the alias is
  claimed, you are testing the platform-issued name, and the origin is wide open — nothing
  may trust CDN viewer headers yet (phase 6).
- **That the load-balancer settings will stay set.** They are outside the state file. The
  only thing that keeps them true is re-checking them after every service recreate.
