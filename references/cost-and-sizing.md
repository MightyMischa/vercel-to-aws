# cost-and-sizing.md — you cannot resize your way out of the fixed block

Numbers are from Frankfurt, on-demand, 730 h/month, x86_64, pulled from the live Pricing
API on 2026-08-26. **They will have moved.** What transfers is the shape, the method, and
which levers are worth pulling.

---

## The structural claim, first

> **Load balancer + public IPv4 + database + cache came to ~$75/month before a single
> user arrived.** Compute was ~$41.

The transferable claim is the *ratio and its cause*, not the dollars: **you cannot resize
your way out of the fixed block, and it lands before your first user.** Anyone tuning task
size before looking at the balancer, the addresses, the database and the cache is
optimising the smaller half.

That is deliberately weaker than "the fixed block is the lever, not compute" — because the
levers table below contains real compute levers, and the second-largest single lever
(dropping from two tasks to one with autoscaling, −$20) is one of them. Both halves are
worth pulling; only one of them is invisible until the bill arrives.

---

## Compare against the honest baseline, not the current bill

| Scenario | Monthly |
|---|---|
| What the project actually paid | €25–45 — *almost all free tiers*, and including a terms-of-service risk (the plan forbade commercial use) and a single VM without point-in-time recovery |
| **The same stack, production-hardened** | €110–250 — paid tiers of the PaaS, the database, error tracking, mail, the scheduler, the cache. **This is the honest comparison value, because the free state was not sustainable** |
| AWS, fully built out — **production environment only** | ~$130 ≈ €120 |
| AWS, lean start | ~$83 + $20–30 landing-zone overhead |

Conclusion: *"the price is therefore not what decides."* Cost-neutral to slightly cheaper
against the honest baseline. If you are selling a migration on cost, check which baseline
you are quoting — comparing against a free tier makes any move look expensive and is not
an argument anyone should win.

---

## The line items

| Item | Calculation | $/month |
|---|---|---|
| Compute: 2 web tasks @ 0.5 vCPU / 1 GB | 2 × (0.5 × 0.04656 + 1 × 0.00511) × 730 | 41.4 |
| Load balancer | fixed hourly portion + ~1 capacity unit. **Not reproducible from this page** — capacity units depend on your request profile; price it in the vendor calculator | ~25 |
| **Public IPv4 × 4** (2 for the balancer, 2 for the tasks) | 4 × $0.005/h | 14.6 |
| Database, `db.t4g.small` single-AZ + 20 GB gp3 | $0.037/h × 730 + storage | 29.8 |
| Serverless cache at the 100 MB floor | 0.1 GB × $0.101/GB-h × 730 | 7.4 |
| Object storage + CDN + registry + secrets + logs | CDN free tier covers 1 TB. **The line most sensitive to your traffic** — five services in one opaque figure | ~12 |
| Scheduler + queue | far below the free tier | ~0 |
| **Production environment total** | | **≈ $130** |
| Staging (own balancer, 1 task, smaller instance, no CDN) | | ≈ $85 |
| Landing-zone overhead after the 30-day trials | config, keys, threat detection, security hub | ≈ $20–45 |

**The items every estimate forgets** — check for these by name:

- **Public IPv4 per address**, $0.005/h ≈ $3.65/month each, *and since 2024 also for the
  load balancer's own addresses*.
- **Log ingestion per GB.**
- **Cross-AZ traffic.**
- **Registry storage.**
- The **NAT gateway** (~$35+) — avoided by design here, but it is the default in most
  reference architectures and it is the single biggest silent line.

---

## The levers

| Lever | Effect | Taken? |
|---|---|---|
| 1 task with autoscaling 1→2 instead of a fixed 2 | −$20 | part of the lean configuration |
| **Start without the shared cache** | −$7 | offered — but see the coupling below |
| Smaller database instance | −$14 | yes; the data was 11.6 MB |
| **Ephemeral staging** — `apply`/`destroy` on demand | **−$45…−$60** | yes. This is the biggest single lever, and the three-state-key split is what makes it safe |
| arm64 / Graviton | −$8 | **deliberately not.** Needs its own task definition and an arm build, and would put every local container test under emulation on a Windows machine. *"For $8, deliberately not in the move"* |
| No NAT gateway | avoids +$35 | yes, by design |
| Compute savings plan, 1 year, no upfront | −20 % on compute | deferred until 2–3 stable months |
| Multi-AZ only once there are paying customers | avoids +$30 | deferred; it is an **in-place flag**, so promoting it later keeps the endpoint and the data |

**The coupling that makes one lever dangerous.** "Start without the shared cache" is not
combinable with a CDN in front, as long as the app takes the last `x-forwarded-for` entry:
behind a CDN that is the edge IP, so every client of one edge shares a single rate-limit
bucket. A cost saving became a security regression. See `01-decision-tree.md`.

Lean production, re-derived: 1 task + balancer + 3 addresses + smaller instance + small
items ≈ **$83**; with ephemeral staging and a trimmed landing zone ≈ **$118 total**.

---

## The method, which matters more than any of the numbers

**Re-derive the estimate line by line against the live Pricing API before you commit to
it.** When that was done here, one line came back **60 % low**: staging was estimated at
$45–55 and is actually ~$73, because load-balancer sharing only works inside one VPC and
one account — an assumption that had quietly crossed an account boundary.

The whole estimate moved from $175–200 to $240–260 on that one check. Verify, do not
quote.

> **Those two numbers are different scopes, not a contradiction — label them or you will
> quote the wrong one.** `~$130` is the **production environment alone**. `$240–260` is
> **everything you actually pay**: production, plus a permanently-running staging
> (~$85), plus the landing-zone overhead ($20–45) once the trials lapse. If someone asks
> "what will AWS cost", the honest answer is the second number — and the first lever in
> the table below is the one that removes most of the difference.

---

## Guardrails from day one, not as aftercare

- **Budgets** with alerts at 50 / 80 / 100 % **and a forecast alert** — the forecast is the
  one that warns you before the money is spent.
- **Cost anomaly detection.**
- **Cost-allocation tags** (`Environment`, `Project`, `Owner`) enforced by provider
  `default_tags`. A tag *policy* without an `enforced_for` block only reports
  non-compliance — `default_tags` is the actual enforcement.
- Five minutes of cost explorer per week, grouped by environment.
- **If you have startup credits: record the expiry date and carry it in the cost review.**
  Credits lapse. *"Lapsed credits are the most expensive credit there is."* Here $1,100 of
  credits carried the lean configuration ~9–10 months and the full build-out ~4–5, which
  is also an argument against postponing the migration.

---

## Sizing, restated as questions

| Question | The measurement that answers it, not the guess |
|---|---|
| Instance class | the size of a full dump. 11.6 MB here ⇒ `db.t4g.micro` for staging, `db.t4g.small` for production. **These are this project's answers, not yours** — the point is that a dump size, not a guess, is what picks the class |
| Task count | does anything need a shared store? If not, one — and accept that a rollout is briefly total downtime |
| Cache ceilings | they are ceilings, not reservations. Set them generously |
| Log retention | long enough that an incident found at quarter end still has its request logs. The **migration** log group deserves far longer — it is the record of what changed the schema of production data |
| Registry retention | divide by images-per-commit. "Keep 20" with three images per commit is six commits of rollback depth |

And the three metrics that tell you when to pull a lever back: database CPU credits,
request count at the balancer, and task CPU. *"Scale by measurement, not by feel."*

---

## What this page does not establish

It is a model, not a forecast. It says nothing about your data-transfer volume, your
request profile, or what happens when something unexpected starts writing logs. Set the
budget alerts before the first apply — they are the only part of this page that works
without you.
