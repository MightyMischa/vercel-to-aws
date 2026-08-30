# 01-decision-tree.md — choose the target architecture

Do not assume the answer this migration reached. A different app legitimately lands
somewhere else, and the reasoning below is what lets you tell which case you are in.

Every claim marked *verify* is time-sensitive. The vendor landscape moved twice during
the six months before this migration; assume it has moved again.

---

## The reference target, and what each piece is doing

| Piece | Choice | Why |
|---|---|---|
| Compute | **ECS Express Mode** (Fargate) | AWS's own recommendation since 11/2025 for "containers without operating Kubernetes". Same Fargate compute, automatically wired to a load balancer, HTTPS, autoscaling, security groups and logs, at no cost beyond the resources — and up to 25 services share one balancer. *verify* |
| Database | **RDS PostgreSQL**, single-AZ at start | The data was 11.6 MB. The smallest sensible instance is enough for years. Point-in-time recovery covers data loss until Multi-AZ (which doubles compute) is worth paying for. Multi-AZ is an **in-place flag**, so promoting it later keeps the endpoint and the data |
| Connection pooler | **dropped** | The pooling problem is *caused* by serverless — one pinned connection per query, every function instance opening its own. With a few long-lived processes the arithmetic is trivial |
| Shared cache | **ElastiCache Serverless (Valkey)** | Two roles: cross-instance rate limiting (previously per-process, i.e. brute-force protection per pod) and a shared ISR cache via the framework's own handler hook. ~$7/month at the 100 MB floor |
| Object storage | **S3 + CloudFront** | Replaces all three previous upload targets at once — the platform blob store, the container filesystem (broken today, it does not survive the request), and base64 columns |
| Scheduling | **EventBridge Scheduler → one-off container runs** | See `01b-jobs-taxonomy.md`. One-off named schedules map the durable-sleep semantics 1:1 |
| Secrets | **Secrets Manager**, injected into the task definition | The platform's ~15 environment secrets move over one-for-one |
| CI/CD | **existing workflows + build → registry → service update** | Migrations run as a one-off container task. The existing migration safety gates get **ported to the new host, not thrown away** |
| Network | 2 AZ, public + private subnets, **no NAT gateway** | Tasks sit in public subnets with a public IP and a security group that admits only the load balancer. Saves ~$35/month and one moving part. The cost is that every one-off task needs `assignPublicIp=ENABLED` |

---

## The rejections, and the condition that flips each one

This is the part worth reading. A conclusion transfers badly; a reason transfers well.

**Staying serverless.** *"That is exactly what runs today — and it produces the pain: one
pinned database connection per query, cold-start herds on every deploy, no long-lived
connections for SSE, no process that could carry a scheduler. Keeping serverless would
mean carrying along the most expensive part of the problem."*
→ **Flips if:** your app has no per-request database transaction discipline, no streaming
connections, and no scheduling needs of its own. Then serverless is not the problem and you
are migrating for cost or governance instead — a different exercise.

**App Runner.** Would have been the obvious candidate, scale-to-zero included, but
entered maintenance mode on 2026-04-30 and accepts no new customers. *verify — this is
the single fact the whole compute choice rests on.*

**EKS / Kubernetes.** *"Works, but costs operational knowledge (ingress, certificates,
autoscaler tuning, node upgrades) that a one-person team should not tie up. Remains the
documented fallback — **the same container image runs there unchanged**, so the switching
price is small."*
→ **Flips if:** you have platform engineers, or more than a handful of services. The
container work in phase 2 is not wasted either way, which is what makes this a cheap
option to defer.

**Aurora Serverless v2.** *"The 0-ACU pause saves money exactly when nobody is there — and
costs ~15 seconds of wake-up time exactly when everyone arrives in the evening. The wrong
trade for this usage profile."*
→ **Flips if:** your traffic is genuinely diurnal-flat or bursty-unpredictable rather than
concentrated in a known window. This is a **usage-profile** question, not a cost one.

**API Gateway.** *"It is the building block for Lambda backends. Here the load balancer
terminates (it comes with Express Mode at no extra effort), auth, CSRF and rate limiting
already run in the middleware, and API Gateway would of all things prevent Server-Sent
Events, because it buffers responses."*
→ **Flips if:** you need per-route throttling, usage plans or API keys as a product
surface, and you do not stream.

**RDS Proxy.** ~$22/month for a problem that no longer exists once you have long-lived
processes.
→ **Flips if:** you keep any serverless component that talks to the same database.

**The CI provider's own `schedule` trigger.** *"Usable as an emergency igniter, but
GitHub guarantees no punctual firing (delays and skipped runs under load are documented
behaviour, minimum 5 minutes). For reminders that are supposed to reach humans, too
shaky."*
→ **Flips if:** nothing user-visible depends on the firing time.

**arm64 / Graviton.** Saves ~$8/month at two tasks. Refused: it needs its own task
definition, an arm build, and would put every local container test under emulation on a
Windows development machine. *"For $8, deliberately not in the move."*
→ **Flips if:** your developers are already on arm, or your compute bill is large enough
that 20 % matters. Note that this decision is why the cost model is computed on x86.

---

## The couplings — decisions that look independent and are not

This section exists because each of these was found the hard way.

**Skipping the shared cache × putting a CDN in front.** The cost model offers "start
without the shared cache, −$7/month; with one task an in-process rate limiter and a local
ISR cache suffice." That is true **only without a CDN**, and only while the app still
takes the *last* `x-forwarded-for` entry. Behind a CDN that entry is the edge IP, so every
client of one edge shares a single rate-limit bucket. A cost lever silently became a
security regression. Either fix the XFF parsing first, or take both decisions together.

**Task count > 1 × every shared store.** Two tasks are correct only while the shared store
is genuinely shared, and the failure is quiet: the store degrades to per-task in-process
counters, keeps serving traffic, and says so in one throttled warning a minute. So
`task_count > 1` is gated on a probe, not on configuration — and on a probe **per store**,
not one store. Asking the question of the rate limiter and not of the cache handler is
exactly how a per-task page cache shipped unnoticed.

**Trusting CDN viewer headers × locking the origin.** A CDN's own `*-Viewer-*` headers are
not documented as un-spoofable, and the managed origin-request policies add no generated
headers. Trust has to be manufactured by your own viewer-request function — **and is worth
nothing until the origin refuses everything that did not come through the CDN.** At one
proxy hop an unlocked origin lets anyone who reaches the load balancer directly write
their own rate-limit key and audit IP.

**Custom hostname × the certificate authority's CAA check.** If the hostname is currently
a CNAME to the old platform, a CAA lookup chases that CNAME and may find records that do
not authorise your new certificate authority. See `06-first-rollout.md` — the point here
is that "which hostname" and "when can I get a certificate" are the same decision.

**No NAT gateway × every one-off task.** Saving the NAT is right, and its price is that
`assignPublicIp=ENABLED` becomes mandatory everywhere, forever, including in the
`-target` list of the first apply. Write it down once rather than rediscovering it per
task.

**Multi-AZ, task count and instance class × when, not whether.** All three are in-place
changes. Start at the smaller value deliberately and record the trigger for raising it in
`MIGRATION.md`, rather than paying for headroom from day one or discovering later that
nobody decided.

---

## Sizing the first environment

Take the smallest thing that is honestly enough, and write down what would change it.

| Question | The measurement that answers it |
|---|---|
| Instance class | The size of a full database dump. 11.6 MB here — *"the migration is not a data-volume problem, it is an architecture and operating-model problem"* |
| Task count | Does anything require a shared store? If not, one task, and a rollout is briefly total downtime |
| Cache ceilings | These are ceilings, not reservations. Set them generously; you pay for use |
| Log retention | Long enough that an incident found at quarter end still has its request logs. The migration log group deserves far longer — it is the record of what changed the schema of production data |
| Registry retention | Divide by the number of images one commit publishes. "Keep 20" with three images per commit is six commits of rollback depth |

---

## What this step does not establish

It picks the shape. It does not prove any of it works for your app — that is what the
phase gates are for, and the first one that can genuinely surprise you is phase 2, not
phase 3.

It also assumes you are moving the whole thing. If the honest answer is "decouple this
service first, then move", say so now: the source project's external reviewer argued for
decoupling *instead of* migrating, and the answer given was **"first move, then decouple
incrementally — not instead."** That is a defensible answer, not a universal one. What is
not defensible is doing both at once.
