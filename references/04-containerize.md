# 04-containerize.md — phase 2, the application image

**Effort: 3–4 person-days. It is the largest single item of the whole move.** Phases 0,
0.1, 1, 3, 4 and 6 together are about eight days; this one is three to four.

That framing is not decoration, and getting it wrong has a specific consequence. Call
containerisation "groundwork" and you schedule it as half a day inside another phase — and
then you produce a phase that **cannot be finished**, because eight independent failure
modes are queued behind each other and each one is only visible after the previous is
fixed. The reason is simple and checkable in your own repo:

> `pnpm build` (or your equivalent) appears in **no CI workflow**. It has never run outside
> the platform you are leaving. There is no net that warns you first, so every failure in
> this phase is new and real.

Grep for it before you plan the phase. If the production build only ever ran on the PaaS,
budget the four days.

The other thing that makes the list tractable: **the first rollout runs exactly one task.**
That makes in-memory rate limiting, per-process caches and a middleware self-call *correct
behaviour* rather than hidden bugs. They come due in phase 5, with autoscaling. Do not try
to fix them here.

---

## The eight blockers

In working order. Each one blocked the boot; each was found by running, not reading.

### 1 · `.dockerignore` and the untracked `.env` — *do this first*

**Symptom:** none. The build succeeds and the image quietly contains your live secrets.
**Cause:** there is no `.dockerignore`, and an untracked `.env` sits in the repository
root. `COPY . .` bakes it into a layer — and from there into the **registry build cache**,
which is a mutable repository other jobs pull from.
**Fix:** write `.dockerignore` before the Dockerfile. First block:

```
.env
.env.*
*.pem
.deploy-secrets-DO-NOT-COMMIT-*.txt
backup-*.sql
prisma/.env
```

Then VCS/CI/agent state, `node_modules`, build output, tests, docs, mockups, native
shells. **Do not exclude `scripts/`** — the third image target ships your own database
gates, and they need it.

Belt and braces on top, in the build stage:

```dockerfile
RUN if ls .env* >/dev/null 2>&1; then \
      echo "refusing to build: .env* file in the build context (check .dockerignore)" >&2; exit 1; \
    fi
```

This is **the only genuine security finding of the entire migration review**. Everything
else on this page is an engineering problem.

### 2 · Workspace-local dependencies break the canonical deps layer

**Symptom:** `pnpm install --frozen-lockfile` fails in the deps layer.
**Cause:** the manifest has `link:` / `file:` dependencies (here three local ESLint
plugins). The canonical copy-manifest-then-install layer has no directories to resolve them
against.
**Fix:** copy those directories **before** the install, in the same layer.

### 3 · `postinstall` needs the schema

**Symptom:** the install fails inside `postinstall`.
**Cause:** `postinstall: prisma generate` reads `prisma/schema.prisma`, which the
manifest-only copy has not brought in.
**Fix:** copy the schema before installing. Generalised: **anything your `postinstall`
reads is part of the deps layer's cache key.**

### 4 · Build-time tools in `devDependencies`, and no `binaryTargets`

**Symptom:** the ORM engine or the image library is missing at run time, or is present but
linked against the wrong libc.
**Cause:** `prisma` and `sharp` sat in `devDependencies` and `binaryTargets` was absent.
**Fix:** move `sharp` to `dependencies` (image optimisation runs in-process), set
`binaryTargets = ["native", "debian-openssl-3.0.x"]`. Both then land in the standalone
trace by themselves — **verify that with a `RUN` guard rather than pre-emptively adding
`outputFileTracingIncludes`** (see the tracing guard below). Also install `openssl` in the
base image: the slim Node images lack `libssl3`, which the engines link against.

### 5 · Build behaviour gated on platform environment variables — **the transferable one**

**Symptom:** the build hangs ~**44 minutes** and then OOMs.
**Cause:** the config disabled an expensive source-map upload with `!!process.env.VERCEL`
and widened another path with `!process.env.CI`. **In a container both variables are
empty, so both flipped back on.** The comment next to the first one documented the
44-minute hang — the knowledge was in the repo, the trigger was not.
**Fix:** replace every such negation with an explicit opt-in flag
(`SENTRY_UPLOAD_SOURCEMAPS=true`), and leave it unset in the image build; source-map upload
belongs to a release workflow, not to an image build.

> **The rule, stated generally: never gate build behaviour on platform environment you no
> longer have.** Grep the whole config surface for `process.env.<PLATFORM>`,
> `process.env.CI`, and every negation of them. Each hit is a branch that silently inverts
> the moment you leave. This is the single most transferable line in the phase.
>
> Corollary: **`VERCEL=1 pnpm build` is not a way to isolate the code branch.** It disables
> `output: 'standalone'` entirely and produces a broken artefact. Use a real flag.

### 6 · A dependency downloading a browser on every build

**Symptom:** every build pulls ~**180 MB** of Chromium.
**Cause:** `PUPPETEER_SKIP_DOWNLOAD` unset, for a dependency whose only consumer is a
standalone script that nothing in `src/` imports.
**Fix:** set it in the build stage. Generalised: audit what your install *downloads*, not
just what it resolves.

### 7 · `output: 'standalone'` does not copy `public/` or `.next/static`

**Symptom:** the app boots, answers, and serves no assets and no images.
**Cause:** exactly what it says. Standalone traces server modules; static assets are not
modules.
**Fix:** copy both explicitly into the runtime stage, `--chown` to the runtime user.

### 8 · No liveness route, and boot-time secret validation

**Symptom:** there is no way to smoke-test the container at all.
**Cause:** the only health route does `SELECT 1` (that is *readiness*), and
`instrumentation.ts` validates auth secrets at boot, so the container refuses to start
without them.
**Fix:** add a liveness route — 200, no database, no auth, `dynamic = 'force-dynamic'` so
it actually runs per request — add it to the middleware public list, and give the smoke
test **throwaway** secrets generated in the job, used once, written nowhere. Never bake
them into the image. Why the two routes must never merge: skill rule 3.

More build-and-Next traps, symptom-first, in `gotchas.md` §C — including the `webpackIgnore`
edge-bundle trap, the `NEXT_PUBLIC_*` rebuild rule, and the local-`node_modules` destruction
on Windows.

---

## The six-stage Dockerfile

Six stages, **three of them deployable**.

| Stage | What it is | Why it exists |
|---|---|---|
| `base` | Node, **pinned by digest**, plus `openssl` and `ca-certificates` | A digest, not a tag: bump deliberately, never by tag drift. Also, **Corepack is gone from Node 25** — pin a version that still ships it, or install pnpm another way |
| `pnpm` | Corepack enable + `pnpm@<exact>`, `CI=true`, `HUSKY=0`, `PUPPETEER_SKIP_DOWNLOAD=1` | Blockers 5 and 6, plus a git-hook installer that would otherwise run without a `.git` |
| `deps` | manifest + lockfile + `.npmrc` + the workspace-local packages + the schema, then install | Blockers 2 and 3. Also writes the resolved CLI version to a file the `migrate` stage reads |
| `build` | build args, `COPY . .`, the `.env*` refusal, the build, **the tracing guard** | Blockers 1 and 5 |
| `runtime` | standalone + `.next/static` + `public/`, non-root, `HOSTNAME=0.0.0.0`, `PORT=3000`, entrypoint | Blocker 7 |
| `migrate` / `dbtools` | see below | The CLI is a devDependency; the gates need the VPC |

**The tracing guard is the part people skip.** After the build, assert that the standalone
output actually contains what the runtime needs.

> **Assert only what your repo has TODAY.** The guard below is the source project's, at
> the end of the migration. Two of its lines — the cache handler and the cache client —
> are **phase 5 artifacts**, and asserting them in phase 2 makes the build fail by
> construction on a repo that has not written them yet. Start with the first line plus
> whichever native binaries your stack traces, and **add a line to this guard as each
> phase 5 adapter lands**. The guard is a ratchet, not a fixed list.

Phase 2, on a repo that has not started phase 5 — the portable core:

```dockerfile
RUN test -f .next/standalone/server.js \
 && find .next/standalone -name "libquery_engine-*.so.node" | grep -q . \
 && find .next/standalone -name "sharp-linux-x64-*.node" | grep -q .
```

Drop either `find` if your stack has no such native dependency; keep the `server.js` test
always. What matters is that the assertion exists at all, not that it matches this list.

After phase 5, the same guard has grown two lines — and this is what it looked like at
the end:

```dockerfile
 && test -f .next/standalone/cache-handler.js \
 && test -f .next/standalone/node_modules/ioredis/package.json \
```

Plus a second, stronger proof in the runtime stage, where `/app` **is** the standalone
root and there is no parent `node_modules` to fall back on:

```dockerfile
RUN node -e "require('ioredis'); require('/app/cache-handler.js')"
```

That turns a future tracing regression into a **build failure** instead of a 500 on the
first image request or the first rate-limit check. A half-copied package — the package
itself without its transitive deps — fails here rather than in production.

### Why three deployable targets

- **`runtime`** — the server. Non-root. Its entrypoint composes the database URL from the
  `PG*` pieces when it is not already set, so a **rotated managed password** needs neither a
  new image nor a second secret. The URL is never printed.
- **`migrate`** — the ORM CLI is a **devDependency and is absent from the standalone
  output**, and the package store cannot be cleanly copied out. So this stage installs the
  CLI fresh, pinned to *the exact version the deps stage resolved*, plus the schema and the
  migrations. Nothing else.
- **`dbtools`** — your own database gates plus a real client. The database is reachable
  **only from inside the VPC**, so the gates that used to run on a CI runner cannot reach it
  any more. This target carries the full dependency tree, the schema, the migrations, the
  `scripts/` directory and `postgresql-client` (for replaying a COPY-format dump, which the
  ORM cannot do). Deliberately not merged into `migrate`: that one stays lean and runs on
  every deploy.

---

## The publish workflow: build → prove → *then* push

The gate order is the whole design. Nothing reaches the registry before the artefact has
proven itself **on this runner**.

| Step | What it does | Fails the run when |
|---|---|---|
| 1 | Show the OIDC claims (`sub`, `aud`, `job_workflow_ref`) — never the token | — (diagnostic; see the casing trap in `03-iac-foundation.md`) |
| 2 | Assume the publisher role, `sts get-caller-identity` | Wrong account or wrong environment casing |
| 3 | Resolve build args from the environment's **Variables** (never secrets — they are inlined into the client bundle anyway) | See the prod differences below |
| 4 | Build `runtime`, `migrate`, `dbtools` with `load: true, push: false`, registry cache per branch + default-branch fallback | Any of the eight blockers |
| 5 | **Size and layer hygiene:** log each size; `docker history --no-trunc` must not mention `.env`; **and** a filesystem scan `find / -xdev -name '.env*' -not -path '*/node_modules/*'` inside the image | Blocker 1 regressed |
| 6 | **Smoke:** run the runtime image with throwaway secrets and a `DATABASE_URL` pointing at a **closed port**, poll `/api/health/live` for 60 s | Liveness depends on the database after all |
| 7 | **Migrate:** run the migrate image against a disposable Postgres **of the target major**, assert `<n> migrations found`, then re-run `migrate status` and assert `Database schema is up to date` | A migration is not replayable from empty, or is not idempotent |
| 8 | Push all three, then `describe-images` to confirm | — |

Two details in step 5 and 7 that are easy to drop. The `.env` check is **two** checks: a
layer-instruction grep and a filesystem scan, because a file can arrive without a layer
instruction naming it. And the throwaway Postgres must be the **target** engine major
(here `postgres:17`), not the one your local compose file pins to mirror the *current*
production database — those are two different questions and both are right.

### The five deliberate differences of the production publish workflow

It is a separate file rather than a matrix, and four of these are why.

1. **`workflow_dispatch` only, with no free-form `ref` input.** Staging rebuilds on any
   branch when an image input changes, which is right for an environment that exists to be
   rebuilt. In prod that would mint an immutable `prod-<sha>` from unreviewed code, and
   since the lifecycle rule matches the `prod-` prefix and one commit publishes three
   images, twenty commits of branch noise **evicts the artefact production is running on
   from its own rollback window**.
2. **A missing `NEXT_PUBLIC_*` is a hard failure, not a `::warning`.** Staging falls back
   to placeholders because its URL did not exist until the first rollout. In prod the same
   fallback bakes `https://staging.invalid` into an immutable client bundle and **nothing
   downstream catches it** — the smoke test asserts the value it was built with, Terraform
   validates only the tag shape, and the mismatch surfaces months later as invitation links
   to a host that does not exist. There is no runtime rescue: it is inlined at build time.
3. **The app URL is asserted to equal the expected value exactly**, and the built bundle is
   grepped for both the placeholder (must be absent) and the real host (must be present). A
   typo is as unrecoverable as an empty value and looks like nothing.
4. **The smoke test runs the image with the URL it was *built* with**, read back out of the
   build args. Staging's hardcoded constant happens to agree with its own fallback, which
   means that test agrees with the bug instead of catching it.
5. **The tag comes from the commit actually checked out, and that commit must be an
   ancestor of the default branch.** `github.sha` is the SHA of the ref *at dispatch time*;
   a branch that moves in between would push one commit's image under another's immutable
   tag — or worse, see the unrelated tag already present, **skip the push, and finish
   green having published nothing.** So: `fetch-depth: 0`, `git rev-parse HEAD`,
   `git merge-base --is-ancestor "$SHA" origin/main`, then `IMAGE_TAG=prod-$SHA`.

---

## The acceptance criterion

| Check | Pass condition |
|---|---|
| Runs **locally native** and on the CI runner | Both. Native matters: an emulated local build leaves you unable to tell an architecture problem from a code problem, and it is the reason `linux/amd64` was chosen over arm64 on an x64 workstation |
| Liveness | `/api/health/live` answers **200 with no database** — the container is started with a `DATABASE_URL` pointing at a closed port |
| Migrations | The `migrate` target applies **every** migration to a throwaway Postgres **in the same CI job**, and a second run reports nothing to do |
| Secrets | `docker history` contains no `.env`, **and** no `.env*` file exists in the image filesystem |

**Measured result (2026-08-27):** runtime image **170 MB compressed / 472 MB unpacked**;
migrate image **194 MB / 568 MB**; boot **< 1 s**; **110/110 migrations** green (121 by the
time phase 3 ran them against RDS); ~10 min locally, **13.5 min on `ubuntu-latest`**.

Always say which size number you mean — `docker images` reports the unpacked figure and
the containerd store shows both, so "718 MB" and "170 MB" can be true of the same image.

---

## What this phase does not establish

- **Nothing runs on AWS.** The image sits in a registry. No cluster, no service, no
  database; the first RunTask is phase 3, and the first served request is phase 4.
- **The build is not hermetic.** At least one dependency here is fetched from a vendor CDN
  at build time, outside the package registry. Note the egress; do not assume an airgapped
  build works.
- **The registry cache saves less than it looks.** `COPY . .` invalidates the build layer on
  every commit, so the cache only buys the deps layer — about a minute of a 12–14 minute
  build. Accept it or restructure the copy; do not report it as a cache bug.
- **The staging artefact is not bit-identical to production's.** One image per environment
  is a consequence of build-time inlining. Staging and production share a **commit**, not an
  artefact. Anything you want to conclude from a staging test must survive that.
- **Multi-task correctness is untested and, for now, irrelevant.** In-memory rate limits,
  per-process caches and any header parsing that assumes a single proxy hop are all still
  wrong. They become due in phase 5, behind the shared-store gate.
- **The three image variants have not yet met their lifecycle rule.** Retention was sized
  for one image per commit; three per commit is what actually ships. Fix the count before
  the first rollback you need.
