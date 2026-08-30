# adapting.md — when the target project is not this one

The playbook assumes a containerisable Next.js app with a Postgres database, migrating
from Vercel, run by a very small team on Windows. Here is what changes when it is not.

Read the row that applies, then go back to `SKILL.md`.

---

## Already on AWS

**Skip phase 0 and 0.1** — but check five things first, because a landing zone someone
else built usually has one of them missing:

1. Is there a **permission set that can create IAM roles and an OIDC provider** without
   being full admin? `PowerUserAccess` cannot, and that discovery costs half a day.
2. Is the **state backend** a shared one, and does its key policy name role ARNs that can
   vanish? Delegate to IAM `:root`.
3. Are you **allowed to create a second governed region**? You need one for the
   certificate that fronts a CDN.
4. Do the **tags** the organisation requires exist in your provider `default_tags`?
5. Is there a **budget** on the account you are about to put a load balancer in?

Start at phase 1, and keep its acceptance criterion: a CI run with no repository secret
pushes an image. In an existing account that gate usually fails the first time, on trust
policy scoping, which is exactly what it is for.

## Coming from Heroku / Render / Fly / Railway rather than Vercel

Most of the playbook holds; the inventory changes. Drop the `NEXT_PUBLIC_*`, edge-runtime
and `waitUntil` rows. Add:

- **A buildpack you never had to look at.** Phase 2 is still the largest item, and now you
  are writing the Dockerfile from a runtime you did not choose. Budget the same 3–4 days.
- **An attached database you cannot `pg_dump` without a plan change**, in some cases.
- **A process model in a Procfile** — a web dyno and a worker dyno map onto two services
  from one image, which is what phase 1's platform split is for.
- **Ephemeral filesystem** is the same trap under a different name.

In `gotchas.md`, `V`-classed rows are the ones to skip — **but read the class column
sceptically before you skip anything.** Three traps that look Vercel-shaped are not: CAA
inheritance through a CNAME (every PaaS edge publishes CAA), the CDN's 403 window during a
DNS flip (pure AWS behaviour, and it carries the zero-downtime trick), and build behaviour
gated on `!process.env.VERCEL` / `!process.env.CI` (every CI system sets `CI`). Everything
`AWS`, `T` and most `K` still applies. Rows classed **`N`** are framework-specific (Next.js);
skip those only if you are also not on that framework — see "Not Next.js" below.

## Not Next.js

Drop from the inventory: `NEXT_PUBLIC_*` build-time freeze, `output: 'standalone'`,
`export const revalidate` / `revalidateTag`, the cache handler hook, the image loader,
and the edge-runtime `webpackIgnore` trap.

Keep everything else, and keep three rules that people assume are Next-specific and are
not:

- **Never gate build behaviour on platform environment variables you no longer have.**
  Any framework's config can contain `!process.env.CI` or the platform's own flag.
- **Build-time inlining of public config.** If any value is baked into a client bundle,
  you get one image per environment and a domain change is a rebuild.
- **The shared-store question survives the framework.** Deleting the framework's cache
  handler does not delete phase 5's gate — it *retargets* it. Ask of **every** store you
  do keep (sessions, rate limits, queues, any second-level cache): is it actually shared,
  and does every multi-key operation on it work on a clustered endpoint? Asking it of one
  store and not another is the exact failure that shipped a per-task page cache unnoticed.
- **Liveness ≠ readiness**, with the latency argument. That is a load-balancer property,
  not a framework one.

## No ORM migrations

Phase 3's migrate task family becomes whatever applies your schema. Keep the shape: a
**separate, lean image** that is not the runtime image, run as a one-off task inside the
VPC, with its own long log retention, and a `status`-style second run asserting the
result.

Phase 6's schema diff still applies and is still the one genuine unknown — you just build
the "what the migrations would produce" side differently. Keep the **two comparisons**:
whatever your tool sees, plus a raw schema dump diff, because the tool almost certainly
cannot see grants, policies, functions and triggers.

## No row-level security

Delete the RLS gates from phase 3 and phase 6, and drop the `K`-classed RLS rows in
`gotchas.md`. Keep three things:

- The app connects as a **least-privilege role, never the master**. The reason survives
  RLS: the master bypasses everything and a compromised app should not.
- **`--no-acl` still hides your grants** in a schema diff.
- The **restore session settings** — the replication-role trick for circular foreign keys
  is unrelated to RLS.

## A monorepo

Phase 2 changes most:

- The build context is the repo root, so `.dockerignore` matters more, not less.
- Workspace-local dependencies (`link:` / `workspace:`) must be copied before the install,
  and there will be more of them.
- Decide **one image per app** or one image with multiple entrypoints. The three-target
  pattern here (runtime / migrate / tools) is the second, and it is cheaper.
- The publish workflow's path filter needs the shared packages in it, or a change to a
  library never republishes.

## More than one service

The platform/env split already anticipates this: the registry, trust anchor and shared
roles live in `platform/`. Add services in `env/`, and note that up to 25 Express services
share one load balancer *within an account and VPC* — which is also the assumption that
made the staging cost estimate 60 % too low when it quietly crossed an account boundary.

## No staging environment

Do not skip it — build it and then **destroy it**. That is the point of the three state
keys: `terraform destroy` on `env/` leaves the registry and trust anchor standing, so
bringing staging back is one apply. It is the biggest single cost lever (−$45…−$60/month)
and it is what makes phase 4's *rollback executed* and phase 5's shared-store gate
possible without touching production.

If you genuinely cannot: run phases 4 and 5's gates against production **before** it
carries traffic, which is the window phase 6 gives you anyway.

## A team rather than one person

Two changes:

- **The approval gate becomes real.** Required reviewers on a deployment environment are
  unavailable on a private repository without an enterprise plan — the source project hit
  this and left production publishing as a manual dispatch. With a plan that supports it,
  wire it and delete that footnote.
- **The operator blocks stop being one person's afternoon.** Assign them explicitly in
  `MIGRATION.md`; the failure mode is two people each assuming the other took the DNS
  step.

Parallelism does not help much beyond that. Containerisation and network-and-data are the
only genuinely independent phases.

## Preview environments per pull request

This is the one real workflow loss, and it should be a decision rather than a discovery.
The options: build it (one service per PR, created and destroyed by Terraform), accept a
shared staging, or accept the loss. It was left open deliberately in the source project.

If you build it, note that it multiplies the fixed block — a load balancer and public
addresses per environment — unless the services share one balancer inside one VPC.

## Windows vs Linux/macOS

Most of `gotchas.md` §F evaporates on a Unix machine: the codec crash, the MSYS path
conversion in both directions, the PowerShell dump truncation, the Node path form.

Two survive: `terraform fmt | head` swallowing the exit code, and heredocs mangling
backslashes and regexes in generated scripts.

---

## The parts that do not adapt

Whatever else changes, these hold:

- **Containerisation is its own phase and the largest item.** Every plan that calls it
  groundwork produces a phase that cannot be finished.
- **Prove the pipe before the cargo.**
- **A phase closes on a command, not a judgement** — and the phase-4 criterion is a
  rollback *executed*.
- **Acceptance and switching the old platform off are two separate actions.**
- **Production is not green-field.** Ask what the restored database points at that does
  not travel in the dump.
- **Every gate states what it cannot see.**
