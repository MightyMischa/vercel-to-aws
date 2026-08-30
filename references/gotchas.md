# gotchas.md — 180 traps, symptom first

Every row here cost someone real time during one migration off Vercel onto AWS
(2026-08-25 → 2026-08-30). Almost none were found by reading code — they were found by
running into them. (The exception is the container review, which did read the repo, and
found the one genuine security defect in it. The "not one came from reading the code"
claim at the foot of this page is about the **cutover phase** specifically, and it holds.)

**How to read the class column** — it tells you whether a row can apply to *your*
project:

| Class | Meaning |
|---|---|
| `V` | Vercel-specific — exists only because you are coming from Vercel |
| `AWS` | generic platform trap; any migration onto AWS can hit it |
| `N` | framework-specific (Next.js here) — drop it if your framework differs; see `adapting.md` §"Not Next.js" |
| `K` | source-project-specific — a worked example of a *class* of problem, not a literal warning for you |
| `T` | tooling / Windows / CI — the traps **the agent running this skill** hits, not the infrastructure |

A `K` row is still worth reading: it is there because the *shape* recurs. But do not
treat it as a checklist item for a different codebase.

**Class it by what makes it true, not by where you met it.** A trap is `V` only if
leaving Vercel is what creates it. CAA inheritance is RFC behaviour, a CDN 403ing an alias
it does not yet serve is CloudFront behaviour, and gating a build on the platform's own
environment variables is a mistake every PaaS lets you make — none of those are `V`, and
classing them `V` tells a Heroku reader to skip the evidence.

Category counts: AWS platform 46 · Terraform 18 · container build & Next.js 30 ·
database & dump-restore 27 · application adapters 25 · operator tooling/CI/Windows 34.

---

## A · AWS platform

ACM/CAA · CloudFront · ECS & Express Mode · ALB · RDS · ElastiCache · EventBridge ·
IAM/OIDC · Route 53 · Secrets Manager · Control Tower & SCPs

| Symptom the operator actually sees | What it really is | Fix | Class |
|---|---|---|---|
| `request-certificate` ends in `CAA_ERROR`; looks exactly like a DNS typo | CAA inherits downward **and chases the CNAME** (RFC 8659 §3) — this is registry behaviour, not one vendor's. The app hostname is a CNAME to the old platform, and **every PaaS edge publishes CAA**: here sectigo, pki.goog, globalsign, letsencrypt — none of them Amazon. ACM may therefore issue for **nothing** under that name | Use a sibling hostname that inherits from the CAA-free apex, or remove the alias first (see the A-record row). Check **before** requesting, not after. `dig CAA` the name *and* everything its CNAME chain lands on | AWS |
| A `FAILED` certificate stays FAILED whatever you do | ACM certificates are not reanimatable | New `request-certificate`, new validation record. Budget for it | AWS |
| "We moved the zone to Route 53, so CAA is solved" — it is not; `list-certificates` still returns `[]` | CAA chases the **CNAME target**, not the zone host. Who serves the zone is irrelevant, whichever provider the old platform is | Remove the CNAME, not the registrar | AWS |
| Worry that the A-record workaround only survives until renewal | Measured: **ACM re-checks CAA at renewal**, 45–60 days before expiry | The alias must not be restored while the certificate is in use. Decide before the switch, not after | AWS |
| CloudFront answers **403** for 10–30 min after the DNS flip | Pure CloudFront behaviour: it 403s an alias it does not yet serve, and the certificate request + validation + apply all happen inside that window | Swap the CNAME for an **A record** first. Take the addresses from the **old platform's own documented apex A record** — do not guess and do not read them out of a resolver's answer for a different name; the source project's were `216.198.79.1` and its two siblings. Verify each one with `curl --resolve <host>:443:<ip> https://<host>/api/health/live` **before** touching DNS: the old platform kept serving over them — 200/`tls=0` on all three, identical certificate = same edge. Then request the certificate, apply the alias, then flip. Ran with **zero downtime, 10/10 probes 200** | AWS |
| Custom domain returns 404 on the load balancer; everything except the managed hostname fails | The Express-managed ALB matches only its own hostname; all else falls into a 404 `fixed-response` default | Add your host to the **existing** listener rule via `modify-rule`. A second rule breaks: Express shifts weights between two target groups on every deploy and a separate rule does not follow | AWS |
| After a `modify-rule`, even the managed hostname 404s | `modify-rule` replaces the **whole** condition list | Always rewrite the host condition to include both names | AWS |
| Long cron/job requests die at exactly 60 s | ALB idle timeout defaults to 60 s; the daily run budgets 300 s | Set 350 s. **Owned by Express, not Terraform** — re-check after every service recreate | AWS |
| RunTask sits ~2 min in PENDING, then STOPPED, no image pulled | No NAT gateway in the VPC | `assignPublicIp=ENABLED` on **every** RunTask, always | AWS |
| `CreateDBSubnetGroup` / `CreateDBParameterGroup` fail: `InvalidParameterValue: … must not contain non-printable control characters` | An em dash in the `description`. IAM does not care; RDS does | ASCII-only in RDS descriptions. Documented and still walked into twice | AWS |
| `terraform plan` proposes the same no-op change forever | `rds.force_ssl` is a **static** parameter | `apply_method = "pending-reboot"` | AWS |
| SSO dies mid-apply with `InvalidGrantException` | The operator permission-set session is 4 hours | `aws sso login --profile <name>`. It is the reason — do not guess at something else | AWS |
| `terraform apply` fails with `InvalidArgument` **after 22 resources already exist** | CloudFront `Comment` is capped at **128 chars** (ours was 144). Hard error at CREATE, no truncation. `validate` and `plan` cannot see length limits | Keep comments short; check lengths by hand before apply | AWS |
| Route 53 change-batch rejected as `Invalid XML … cvc-maxLength-valid` — reads like a malformed batch | The change-batch `Comment` is capped at **256 chars** | Shorten the comment | AWS |
| ECS task never starts, no container log at all | The task definition's `secrets` block names a secret that does not exist yet. **ECS resolves every entry before the container boots** — one missing name means the task never starts, and the error names nothing. In the shipped tree that list is fed by `var.optional_secret_names`, which is a **Terraform variable of the source tree, not an AWS concept** — yours will be whatever populates the container's `secrets` | Keep that list **empty** until the secrets exist, then set it to what actually exists. Order: create the secret, upload its value, *then* add the name and apply | AWS |
| `describe-secret` says the secret is there, the app still behaves as if it is not | Uploading is half the job; the secret must also be **injected** into the task definition | Verify via the task definition or a health endpoint, never via `describe-secret` | AWS |
| A secret cannot be injected into ECS at all | It was stored as `--secret-binary` | Always store as **SecretString**; pass values via a `file://` tempfile, never argv | AWS |
| The first `env` apply of a fresh account cannot be run in one step | The readiness probe needs a database role that the same apply creates | Documented two-step apply — and see the `-target` row in section B | AWS |
| The EventBridge Scheduler apply fails on the trust policy | `aws:SourceArn` was scoped to `schedule/<group>/*`; AWS requires the **schedule group ARN**. A schedule-shaped ARN does not over-restrict — Scheduler cannot assume the role at all and `CreateSchedule` fails during the apply | Use the group ARN. Found against the vendor doc, not by reading code | AWS |
| A client can forge `CloudFront-Viewer-Address` and own the rate-limit key and the audit IP | **AWS does not document that CloudFront overwrites a client-sent `CloudFront-*` header**, and `Managed-AllViewerExceptHostHeader` adds no generated headers at all | Manufacture the trust yourself in a viewer-request function. Measured: a forged `1.2.3.4:1` leaves as the real client address | AWS |
| Origin-lockdown apply fails — *"the parameter Header Name … is not allowed as both an origin custom header and a forward header"* — and plan and validate were green twice | The origin request policy excluded the verify header via `allExcept`; the API counts an **exclusion** as a forward header | Do not reference the header in the origin request policy at all | AWS |
| Every request 404s after an apply | The origin-verify secret defaults to empty, so CloudFront stops sending the header while the ALB rule still demands it | Pin it in a gitignored `*.auto.tfvars` **and** in the secret store. Auto-loaded on purpose, so whoever has the file cannot forget it | K |
| Origin lockdown "done", but the direct-to-ALB probe returns 200 | It **must** time out. A 200 means the load balancer's own hostname is still open to the internet | Do not enable viewer-header trust until that probe times out | AWS |
| `MGET` against the cache answers `CROSSSLOT` | ElastiCache Serverless is **cluster mode**; multi-key operations need a shared hash tag | Group keys under one hash tag. Measured in-VPC: `SET`/`GET` ok, `INCR`+`EXPIRE` ok, `MGET` on plain keys CROSSSLOT, `MGET` on shared-tag keys ok | AWS |
| A post-apply CloudFront test fails and looks like a broken config | You measured the old state; a distribution config change takes minutes | `aws cloudfront wait distribution-deployed --id <id>` before testing | AWS |
| A PITR restore instance lands in a nonexistent default VPC | `restore-db-instance-to-point-in-time` needs subnet group, security group and parameter group **explicitly** | Pass all three. The drill took 11 min to `available` | AWS |
| The Express service cannot be created "the default way" | Express's default path wants default subnets; a Control Tower account has **0 VPCs, 0 clusters** | `network_configuration` with ≥2 subnets is mandatory, which **forces** the network phase before the rollout phase | AWS |
| Changing an Express infrastructure or execution role forces a service replacement | Those roles are immutable after creation | Create them in the `platform/` state, never in `env/` | AWS |
| You need the load-balancer ARN for the idle timeout and the origin security group, and Terraform does not have it | `aws_ecs_express_gateway_service` exports `ingress_paths[].endpoint`, **not** the LB ARN | Read it via `describe-express-gateway-service` (external data source or CLI) | AWS |
| A one-off task fails **as silence**: ~2 min PENDING, then STOPPED, **empty log stream** — or `aws logs get-log-events` simply returns nothing right after a task ends | **One symptom, two causes, and they are minutes apart in practice.** (a) *Lag* — the stream appears a few seconds after the task stops, so an immediate read is empty and means nothing. (b) *Stale revision* — `run-task` takes the latest **ACTIVE** revision, usually a hand-registered one rather than the IaC's, and its pinned image has since been pruned by the retention rule. Reads exactly like "the probe ran and printed nothing" | Ask once more before concluding "no output". If it is still empty the reason is only in `describe-tasks → stoppedReason` — then pass **all** image tags on every apply, and address the Terraform-owned revision explicitly (`<family>:<revision>`) instead of letting `run-task` pick | AWS |
| `run-task --overrides` rejects a 12 KB script | Container overrides are capped at **8192 bytes** | Put the script in object storage under a prefix the task role can read | AWS |
| `run-task --overrides file://…` fails with *"text contents could not be decoded"* — sounds like a binary file | The file must be **pure ASCII** | Escape non-ASCII to `\uXXXX` | AWS |
| Fear that `CREATE ROLE … BYPASSRLS` needs a real superuser, since the RDS master is only `rds_superuser` | It works anyway — 121 migrations ran through | Concern was unfounded. Do not redesign around it | AWS |
| Migrations fail because they `SET LOCAL ROLE postgres` | The master user must be named `postgres` for those statements | Keep the master user `postgres`; managed rotation handles the password | K |
| Cron alarms fire continuously before the cutover | The schedules point at the production hostname, which is still the old platform, and get 401 | Deliberately accepted noise until the flip — but decide that consciously | K |
| A sandbox account cannot be provisioned | Org account quota `L-E619E033` defaults to 5 | Request an increase; it is not blocking. Terminate the failed Service Catalog record first | AWS |
| The Account Factory artifact is "not found" even as an admin | Account Factory needs `AWSServiceCatalogEndUserAccess` — the admin role does not see the artifact. Product IDs change after **every** Account Factory edit | Always resolve fresh via `search-products` / `describe-product` as the end-user role | AWS |
| A Control Tower baseline enable is rejected | For Landing Zone 4.0 the baseline version is **5.0**; and Control Tower operations run **serially only** | Use 5.0, one operation at a time | AWS |
| The tag policy does not block anything | Without an `enforced_for` block it only **reports** non-compliance | A "negative test" against it is meaningless. Real enforcement is provider `default_tags` plus variable validation | AWS |
| The developer permission set cannot create IAM roles or the OIDC provider | `PowerUserAccess` allows only `CreateServiceLinkedRole` | A separate operator permission set (PowerUser + IAM writes, denied IAM users and SSO/Control Tower roles) | AWS |
| API calls hit the wrong region | `sso-admin` lives in the Identity Center's region; `organizations` lives in **us-east-1** | Set the region per service | AWS |
| Security Hub shows the management account `PENDING` and it looks broken | Docs: it can take **up to 24 h** to leave PENDING | Wait, then re-check `list-configuration-policy-associations` | AWS |
| Promotional credits are invisible in the Free Tier API | `freetier GetAccountPlanState` does not show them | Read Billing → Credits, and note the expiry there | AWS |
| Random region calls fail with `UnauthorizedOperation` | The Control Tower region-deny SCP | Keep `us-east-1` governed — ACM-for-CloudFront lives there | AWS |
| SSO role ARNs disappear out of a KMS key policy and the state becomes unreadable | Reserved SSO role ARNs are not stable; they vanish when the last permission-set assignment is removed | Delegate the key policy to IAM (`:root`). Break-glass is the Control Tower execution role | AWS |
| Production would have gone live with **no background jobs at all** | The scheduler module existed only in the staging root | A missing cron reports nothing — which is why this was found by a run, not by review | K |

---

## B · Terraform

| Symptom the operator actually sees | What it really is | Fix | Class |
|---|---|---|---|
| `aws_ecs_express_gateway_service` config rejected at plan time | `network_configuration`, `scaling_target` and `aws_logs_configuration` are **attributes** (lists of objects), not blocks | Read `terraform providers schema -json` instead of guessing from examples | AWS |
| `auto_scaling_metric` blows up only at **apply** | It is an enum (`AVERAGE_CPU` / `AVERAGE_MEMORY` / `REQUEST_COUNT_PER_TARGET`) | Same fix — check the provider schema | AWS |
| The documented two-step first apply does not work — in **three separate ways** | `-target` follows graph edges. Targeting the one-off task definitions pulls in neither the cluster (a task *definition* is cluster-independent; only RunTask names one), nor the execution role's read on the master secret (it hangs off the role), nor the public half of the network (needed because every RunTask needs a public IP without NAT) | Target all of them explicitly. Corrected by running it and watching it fail twice | AWS |
| `terraform fmt -check` reports success although it failed | `terraform fmt \| head` swallows the exit code | Never check through a pipe | T |
| Local `-chdir=<one root>` is clean, CI's fmt gate is red | CI runs `fmt -check -recursive` over the whole tree; `-chdir` on one root never covers `modules/` | Always check from the repo root | T |
| A saved plan file fails to apply | The plan went stale as soon as the state moved | Re-plan. Never force | AWS |
| `plan` and `validate` green, `apply` explodes on a length limit | Terraform cannot see API-side length limits | Check lengths yourself before applying | AWS |
| A `destroy` of the staging environment would take the registry and the CI trust anchor with it | Platform-level resources were placed in the environment state | **Three state keys** — `bootstrap/`, `platform/`, `env/`. Proven by: a destroy on `env/` leaves the registry and OIDC provider standing | AWS |
| A parallel apply does not block | S3 native locking needs `use_lockfile = true` | Verified: a foreign `.tflock` object makes `plan` abort with HTTP 412 | AWS |
| Task-definition changes never take effect from Terraform | `ignore_changes = [container_definitions]` is set on purpose | Swap the image via `register-task-definition`, then run that revision explicitly | K |
| A fresh clone applies and **strips the CloudFront alias** | A gitignored `*.auto.tfvars` pins the origin-verify secret, the custom-domain flag, the certificate ARN and both lockdown flags. Auto-loaded, so whoever has it never notices | **A fresh clone must recreate that file before any apply.** Say so in the README | K |
| `cloudfront_certificate_arn` is rejected instantly | Validation pins `^arn:aws:acm:us-east-1:` — a home-region ARN is refused | Request the certificate in **us-east-1**. That is why us-east-1 must stay governed | AWS |
| `terraform apply` is blocked even after the user consents | The auto-mode classifier blocks `apply` (especially on DB resources), and also `run-task`, log reads, secret writes and some `gh api` calls — **non-deterministically**; the same command often passes on retry | Generate the plan, hand the file to the user, let them execute. Do **not** route around it via other tools | T |
| An output prints a CNAME while the prepared change-batch has an ALIAS A record | Two valid paths, not a contradiction. ALIAS saves a resolution and costs nothing in Route 53 | Pick one knowingly | AWS |
| Doubt about whether a resource exists in your provider version | Pin the provider (`~> 6.62` here). The Express resource exists since 6.23; the scheduler resource shape was verified against `providers schema -json` | Verify shapes against the pinned version, never against blog posts | AWS |
| The idle timeout and the listener host list drift back after every deploy | Terraform does not own them — the managed service does | Re-apply by hand after each service recreate | AWS |
| Production starts with one task although staging runs two | Deliberate: raised only after the shared-store adapters are proven | Raise via the variable, after the gate | K |
| Two "known" traps from an earlier phase do not reproduce in the new root | Verified: the longest comment is 90 chars and there is no em dash anywhere | Do not spend time re-checking what was already measured | K |

---

## C · Container build & Next.js

| Symptom the operator actually sees | What it really is | Fix | Class |
|---|---|---|---|
| **Blocker 1 — nothing visible at all; the published image quietly contains your live secrets** | No `.dockerignore`, and an **untracked `.env`** sits in the repo root. `COPY . .` bakes it into a layer, and from there into the registry build cache. *The only genuine security finding of the whole review* | Write `.dockerignore` **first**. Gate: `docker history` and a filesystem scan show no `.env` | K |
| **Blocker 2 — `pnpm install --frozen-lockfile` fails in the deps layer**, complaining it cannot resolve a workspace dependency | The manifest has `link:` / `file:` workspace deps (here three ESLint plugins); the canonical copy-manifest-then-install layer cannot resolve them | Copy those directories **before** the install | K |
| **Blocker 3 — the install fails inside `postinstall`**, on a code generator that cannot find its schema | `postinstall: prisma generate` needs the schema **before** the install | Copy the schema before installing | K |
| **Blocker 4 — the database engine or `sharp` is missing at runtime, or is built against the wrong libc** | `prisma` and `sharp` sat in `devDependencies`, and `binaryTargets` was absent | Move `sharp` to `dependencies` (image optimisation runs in-process); set `binaryTargets = ["native","debian-openssl-3.0.x"]`. Both then land in the standalone trace by themselves — verify with a RUN guard rather than `outputFileTracingIncludes` | K |
| **Blocker 5 — the container build hangs ~44 min and then OOMs**, while the same build on the PaaS took minutes | The config disabled its expensive source-map upload with `!!process.env.VERCEL` and widened another path with `!process.env.CI`. **In a container both are empty, so both flipped back on.** Any platform's own flag does this — `HEROKU`, `RENDER`, `FLY_APP_NAME`, `CI` itself | Replace every such negation with an explicit opt-in flag you set yourself. **Never gate build behaviour on platform environment you no longer have.** The single most transferable line in this phase — and it is not framework-specific, so it is **not** skippable when you are coming from somewhere other than Vercel | AWS |
| **Blocker 6 — every build downloads ~180 MB of Chromium** | `PUPPETEER_SKIP_DOWNLOAD` unset, for a dependency nothing in `src/` imports | Set it in the build | K |
| **Blocker 7 — the app boots and answers, but serves no static assets and no images** | `output: 'standalone'` does **not** copy `public/` or `.next/static`. A Next.js fact, unrelated to AWS | Copy both manually into the runtime image | N |
| **Blocker 8 — there is no way to smoke-test the container**: every start either needs the database or throws on missing secrets | There was no liveness route (the health route does `SELECT 1`), and `instrumentation.ts` validates auth secrets at boot | Add a liveness route (200, no DB, no auth), add it to the middleware public list, and give the smoke test dummy secrets — test-only, never in the image | K |
| The deploy fails **after** "Build Completed", with the build and **all 14 CI checks green** | `webpackIgnore` does **not** keep a module out of the Edge bundle. It stops webpack *bundling*; the literal specifier stays in the emitted chunk and the platform scans for **references** | `if (process.env.NEXT_RUNTIME !== 'edge')` wrapped **directly around the `import()`**. Measured: `if (…) throw` with the import outside, and an intermediate `const IS_EDGE`, both still leak | V |
| Log spam: *"ioredis is unavailable on the Edge runtime"* | Same class — a Node-only client referenced from an edge chunk | Gate the import; the acceptance check is an **empty** log grep | V |
| Changing the domain in Terraform changes nothing in the app | `NEXT_PUBLIC_*` is **baked in at build time** | A domain change requires a **rebuild**, not a Terraform change | N |
| The built bundle contains a placeholder hostname | The GitHub environment had **no Variables at all**, so the build args fell back to placeholders behind only a `::warning` | Set the Variables; make a missing `NEXT_PUBLIC_*` a **hard error**, and grep the built bundle for the placeholder | K |
| The app throws at boot | The URL variable must be **https** under `NODE_ENV=production` (the env validator throws). It also briefly stood at the CDN's own hostname | Set the real https URL — and write a literal check for the expected value, which is what caught it | K |
| "`NEXT_PUBLIC_*` freezes, so one-image-two-services is impossible" | Wrong reading. One image means the web and worker services share a **runtime** image, not that an artefact is promoted between environments | **One image per environment**, `NEXT_PUBLIC_*` as build args, tags `<env>-<sha>`. The staging-tested artefact is not bit-identical to production's — only the same commit | N |
| `next` resolves to an empty directory after a few local builds | Repeated local builds **destroyed `node_modules`** (pnpm hardlinks plus the standalone copy, on Windows) | `rm -rf node_modules && pnpm install` | T |
| `VERCEL=1 pnpm build`, used to isolate a code branch, produces a broken artefact | It disables `output: 'standalone'` **entirely** | Not a way to isolate anything. Use a real flag | V |
| The first Docker build fails in unfamiliar ways | `pnpm build` had **never run outside the platform** — it appears in no CI workflow. There is no net that warns you first | Exactly why containerisation is its own 3–4 day phase and not "groundwork" | V |
| The build OOMs | Needs an explicit `--max-old-space-size` (8192 here) | Set it. Repo-wide lint OOMs the same way — lint changed files only | K |
| `corepack` is missing from the base image | Corepack is no longer shipped from Node 25. Nothing to do with Windows or CI — **it hits every platform and every host OS**, and it hits whichever base image you pick | Pin the base image **by digest**, enable Corepack explicitly, run as non-root, set `HOSTNAME=0.0.0.0` | AWS |
| The migrate image has no ORM CLI | The CLI is a devDependency, absent from the standalone output, and the pnpm store cannot be cleanly copied out | The migrate stage installs it fresh at the exact version the deps stage resolved | K |
| The database gates cannot run — they need the client library and `scripts/`, and the DB is only reachable from the VPC | A third build target carrying the full dependency tree plus `scripts/` and a client | Note that `scripts` then has to come **out** of `.dockerignore` | K |
| Every push is a 12–14 min full build and the registry cache seems useless | `COPY . .` invalidates the build layer on every commit; the cache only saves the deps layer (~1 min) | Accept it, or restructure the copy. Cache per branch with a fallback to the default branch | T |
| The build fails with an unknown build arg | A `::warning` line was written to **stdout inside a `>> $GITHUB_OUTPUT` block** and became part of the build args | Warnings to **stderr**; optional args without a value stay unset | T |
| `docker build --check` complains about `FROM --platform` | Known lint | `# check=skip=FromPlatformFlagConstDisallowed` | T |
| The smoke test cannot bind, or the container cannot reach the database | The host port is occupied, and `127.0.0.1` inside a container is the container | Use a free port; reach the host via `host.docker.internal` | T |
| `docker images` says 718 MB but you reported 170 MB | Both are true — compressed vs unpacked; the containerd store shows both | Always say which number you mean | T |
| The first RunTask fails with `Environment variable not found: DATABASE_MIGRATE_URL` | It ran the **old** image, whose entrypoint was still the bare CLI | The image of the commit that introduces the entrypoint must be built **first** | K |
| The registry lifecycle starts pruning pairs unexpectedly | The `-migrate` and `-dbtools` tags count into the same prefix rule, so "keep last 20" becomes ~6 commits of depth | Raise the retention when you add image variants | AWS |
| The build needs egress you did not plan for | One dependency is fetched from a vendor CDN at build time | Note it. The build is not hermetic | K |
| The client library is not found at runtime in an override script | `/app` is read-only for the task user, and ESM resolves relative to the **file** | Symlink `node_modules` into a writable path | AWS |

---

## D · Database, migrations and dump-restore

| Symptom the operator actually sees | What it really is | Fix | Class |
|---|---|---|---|
| The restore fails on `\restrict` | **`psql` 15 cannot read `\restrict`**, which `pg_dump` ≥ 17 emits | Ship a matching `psql` major in the tools image | AWS |
| A dump "succeeds" at 2 MB with 8 of 164 tables and no error | A local `pg_dump` through **PowerShell silently truncated** — and PowerShell swallowed the exit code too | Dump **only** via `docker run --rm postgres:<major> pg_dump`. Then gate it before replaying: `grep -c '^COPY public\.'` equals the table count, no `CREATE`/`ALTER`/`DROP`/`GRANT`/`\restrict`, and `tail -c 200` must not end mid-line | T |
| The restore aborts on `CREATE EXTENSION pg_net` | A full dump opens with it and **RDS refuses the extension** | `--data-only --schema=public --no-owner --no-privileges` | AWS |
| The restore fails on foreign keys | Circular FKs, and a data-only dump has no safe table order | `session_replication_role = replica` for the replay. `ALTER TABLE … DISABLE TRIGGER ALL` is the usual advice and does **not** work — it needs true superuser, which the managed master is not | AWS |
| The restore fails with permission errors **as the owner** | Every table carries `FORCE ROW LEVEL SECURITY`, which applies to the owner too — and a policy does not error, it just matches nothing | Set the application's RLS-bypass GUC for the duration of the replay | K |
| Fear that `SET row_security = off` in the dump will fail against forced-RLS tables | Tested: **not a blocker**, runs clean | Do not spend time on it. One of two wrong hypotheses caught by running rather than reasoning | K |
| The restore collides on primary keys although "the database is empty" | **It was not empty** — 139 rows of migration seed data, in exactly the six tables the dump also carries, at exactly the same counts | Truncate every table first, then replay in one transaction | K |
| The next `migrate deploy` after the restore would break | The old production DB is one migration **behind** the repo, so adopting the dump's ledger drops the row for a column that already exists | Save the target's migration ledger (abort if the row count is wrong; write it to the log so it survives a failure), restore, then write the ledger back | K |
| The first scheduled run after cutover would message 93 historic users | The backfill inside that migration has to be **re-run** after the restore | Re-run it. Not optional — this is the user-visible one | K |
| `psql`, `pg_dump` or your own diff tool rejects the connection string the app uses happily | `?schema=public` is a **Prisma-only** parameter; libpq does not know it and rejects the URL | Strip `?schema=public` for anything that is not Prisma. Found by self-testing the diff tool | K |
| The schema-drift report looks clean and is not | `--no-acl` would have **silently dropped 495 GRANT lines** | Never pass `--no-acl` in a drift dump | AWS |
| Migration checksum drift on production, and CI only warns | Drift is *expected* where production has hand-applied history | Produce a schema diff **production ↔ freshly-migrated before the restore**, and judge every deviation with one sentence. Never blind-align. This step was missing from every earlier plan | K |
| Somebody is about to re-run the schema diff because nobody wrote down what the last one found | The result, recorded here so it is not re-derived: exactly **one nullable column** differed. Section 3 was pure GRANTs, 510 of them to roles that do not exist on the target. **0 `CREATE POLICY` and 0 `ROW LEVEL SECURITY` differences across 115 policies** — the security model replays exactly | The one genuine unknown of the cutover, closed days early. Record *your* equivalent in `MIGRATION.md` the day you run it | K |
| Your own diff pipeline reports "no policies, no grants" and you cannot tell whether that is the truth or a broken tool | It is a plausible-looking empty answer, and the `--no-acl` row above is how it happens. You need a fingerprint to test the pipeline against | A freshly-migrated dump of the source project carries **115 `CREATE POLICY`, 218 `ROW LEVEL SECURITY`, 495 `GRANT`**. Take the same three counts off your own freshly-migrated dump *first*, then assert them against what the pipeline reports | K |
| Right after the gates, the app can no longer log in as the app role | The cross-tenant RLS probe's cleanup **revoked the app role's LOGIN unconditionally** — correct on a fresh environment, destructive on a live one. The store keeps a valid-looking value, Terraform reports nothing, and the only symptom is failed connections in the task logs | Run the four gates in order with the **cross-tenant probe last**, and make its cleanup restore the real credential when one is supplied (`DATABASE_APP_PASSWORD` in the probe's environment). If it has already happened: re-run `bootstrap-app-role.mjs` as the dbtools task, or restate the password from the secret store — the stored value is still the right one. See the reversibility table in `ordering.md` | K |
| The probe fails on a restored database | It seeds a reference row the restored DB already has | Make fixtures idempotent | K |
| Any fixture insert fails on a foreign key | A mandatory FK target is not seeded by migrations | Every fixture needs its own parent row | K |
| Seeding staging wipes things, or refuses to run | The ORM seed has a hard localhost guard and deletes everything | Use a separate, host-allowlisted staging seed script | K |
| Login says "invalid credentials" and it looks like a broken seed | The per-query RLS wrap was off — `RLS_AUTOWRAP` unset. RLS is armed, but only that wrap emits the GUCs the policies read, so **every RLS table returns 0 rows** | Set `RLS_AUTOWRAP=on` as a **mandatory** env in every new environment (the shipped `env/main.tf` hard-codes it, deliberately). It is not an optimisation flag | K |
| Having set `RLS_AUTOWRAP=on`, the connection pool saturates far sooner than the request rate explains | The follow-up nobody looks for: the wrap **pins one pooled connection per query** | Re-evaluate it together with the request-transaction flag **before** raising the task count above 1, not after | K |
| "Production RLS has been off since June" | Misread — that is a historical comment explaining why a gate was red *then* | Do not act on it. Re-read the surrounding lines | K |
| Restore completeness is unclear | Measured: **164 tables, 70 086 dump rows vs 70 084 in the database**, the difference being the deliberate ledger substitution | Use row counts, not "it finished" | K |
| The app is in maintenance mode after the restore | The dump carried the flag | Deliberate. Release it with an explicit update **after** acceptance | K |
| Version-mismatch surprises | Source 15.8, target 17.9; the local compose file still mirrors the old production major | Move the CI migration check to the target major; leave compose mirroring the source until cutover | K |
| The maintenance freeze does not seem to take effect | The middleware caches the flag for 60 s, and admin routes are exempt | Wait **90 seconds**, and perform no admin action inside the window | K |
| You are about to spend 15 minutes on a re-dump you may not need | Measured read-only against the source: **zero inserts across 15 tables, zero updates across 14**, no logins since before the dump | Re-run the delta query immediately before the freeze. All zero means the window drops from ~15 min to ~3. Freeze anyway — it is 90 s | K |
| Migration counts do not match between documents | 110 (plan) → 121 (first RunTask) → **123 applied, 0 pending, 0 checksum drift** (production gate) | Take the count from the gate you just ran, never from a plan | K |

---

## E · Application adapters

| Symptom the operator actually sees | What it really is | Fix | Class |
|---|---|---|---|
| Verification and approval mails never arrive, with no error anywhere | `waitUntil` from the platform SDK is a **silent no-op off-platform** — 6 call sites | Wrapper: use it on-platform, otherwise let the promise run on with a `.catch()`, which a long-lived Node process can do | V |
| An uploaded file is gone after the request | The route wrote to `process.cwd()/public/uploads`; on Fargate that does not survive the request, and with two tasks the second cannot serve what the first wrote | Object storage plus a **task role** (the service had none at all), CDN delivery, and a CSP without the old blob host | V |
| Brute-force protection only counts per task | The rate-limit store was in-process memory | A shared store behind the existing store interface and backend switch — dock onto it, do not reinvent | K |
| Every client behind one CDN edge shares a rate-limit bucket | The context helper takes the **last** `x-forwarded-for` entry. Correct behind a bare load balancer, wrong behind a CDN — that entry is the edge IP | Fix the XFF parsing. **Mandatory before the CDN goes live** — combined with the "start without a shared cache" cost lever it turns admin brute-force protection into one global counter | V |
| The limiter looks shared but a burst still gets through | It **never enforced the shared counter on the request it decided**. The documented `limit + (tasks − 1)` bound holds only for spaced traffic; under a burst it is `limit × tasks` | An authoritative async path at the secret-guessing routes; leave the sync interface untouched. Proof: 401 on attempts 1–5, **429 from 6** with both tasks serving | K |
| Two unrelated limiters throttle each other | **All 36 limiters shared one keyspace** — two different limiters checking the same IP were the same key | Namespace the keys per limiter | K |
| "I saved it but only some requests see it" | **The shared cache was never shared.** The handler reads tag markers with one `MGET` — the app's only multi-key call — which answers CROSSSLOT on a cluster-mode cache, so every task fell back to its in-process store and tag invalidation never crossed tasks, up to the 7-day cap for an entry with no revalidate | Group a namespace's tag markers under one hash tag. **The earlier phase asked this question of the rate limiter and never of the cache handler** | AWS |
| The health endpoint says the store is `ok` while the cache is broken | That probe is a real server-side script `EVAL` against a throwaway key — a **capability** probe, not a ping — and the limiter's operations are genuinely single-key, so it is right and narrow | Describe the state honestly: "two tasks, correct rate limiting, page cache per task" | K |
| Every mail is just a log line and the health endpoint stays green | `EMAIL_PROVIDER` is set **nowhere** and the code default is `console`. This affected staging for weeks; uploading the API key does not change it | Derive it from whether the key is present rather than setting it by hand — the shipped roots do exactly that: `EMAIL_PROVIDER = contains(var.optional_secret_names, "RESEND_API_KEY") ? "resend" : "console"`, so the transport can never be on without its key | K |
| Four routes answer **500** in production mode — register, forgot-password, admin login, demo — while `/api/health` stays green | `TURNSTILE_SECRET_KEY` is missing and the verifier **throws** rather than skipping. The dev auto-skip is not a production state | Upload the key (and its paired `NEXT_PUBLIC_TURNSTILE_SITE_KEY` as a **build** arg — it is baked into the bundle). Acceptance: the widget renders, and a POST without a token is *rejected* rather than throwing | K |
| Every AI route throws on first call | The provider key was absent, and the first value supplied was 30 chars where real ones are ~100 | Check the shape, not just the presence | K |
| **Every admin locked out; 2FA must be re-enrolled** | The TOTP encryption key is a **carry-over**, not randomness. The stored secrets are AES-256-GCM ciphertext, there is **no previous-key fallback**, and admin 2FA is mandatory | The generator must **refuse** these names and exit non-zero, with an explicit per-name override and deliberately no blanket `--force`. Verify the carried value against real ciphertext, read-only | K |
| Every push subscription silently dead, and every build check passes | The VAPID pair is bound by the browser to the public key. A fresh pair is internally consistent and orphans everything | **Cannot be guarded in code** — it is uploaded, not generated. Carry it over | K |
| Lead submissions from the marketing site return **401** after the cutover | `MARKETING_INBOUND_SECRET` — an inbound webhook secret authenticating lead posts, whose **other half lives in a separate marketing-site deployment** that you are not migrating. Rotating one side alone 401s every submission. Grep the *other* repo, not this one | Set both halves in the same window, and name the peer deployment in `MIGRATION.md` so the second half has an owner. Compare by hash prefix — never print the value | K |
| Everyone logged out at cutover | The session, admin-session, trusted-device and calendar-token secrets are also carry-overs | Carrying them means nobody is logged out and nobody re-enrols. An initial "rotate everything" decision was correctly reversed | K |
| Turning the old platform off would break media | Rows were assumed to hold absolute provider URLs that do not travel in the dump | **Moot at a count of zero here** — but the *question* is mandatory: what does the restored database point at that the dump does not carry? | V |
| A migrator written against those URLs returns nothing | The column is **`jsonb`, not `text[]`**, so an `unnest()` query does not run. The same assumption broke the migrator and was walked into a second time | Check the column type before writing the query | K |
| Older uploads keep disappearing | That caller used the local filesystem and was already losing files on **every deploy**, long before the migration | Files under that prefix in the new bucket are orphans referenced by no row | V |
| The CSP blocks the new upload host | The config still allowed the old blob host | Rewrite the CSP for the new origin | V |
| A required key exists in no inventory | It is required by a helper but appears in neither the generator, the task definition's secret list, nor `.env.example` | Inert today — but note it before someone imports it | K |
| **Zero background jobs are running anywhere, and nothing reports it** | The SaaS scheduler registered **zero** functions in every environment, production included, so the whole reminder pipeline had not been running. Predates the migration; surfaced only by checking a merge gate | Verify the replacement registers *before* deleting the old trigger. The HTTP fallback routes still existed, secret-gated, so any job could be fired by hand | K |
| Five more jobs stop the day a PR merges | Merging deleted the `crons` array from `vercel.json` | Cheapest reversal is restoring the entries — one commit, orthogonal to fixing the scheduler. One of them was the daily check that the app still connects as the RLS-constrained role | V |
| "22 jobs need a new home" | Verified: only **5** lose their carrier. 17 are SaaS-cron-triggered functions driven by the SaaS POSTing the **web** service, which keeps working unchanged | The move needs **no worker**. Replacing the SaaS entirely means migrating a running durable-workflow engine mid-platform-change ⇒ a separate phase, after the cutover | K |
| A cron run is scored green although its body timed out | **`fetch()` resolves at the headers** — the body-read timeout was swallowed and counted as success; and `process.exit()` could truncate the failure token the alarm depends on | Read the body with its own timeout; flush before exit | T |
| 21 schedules seem necessary | The daily job is a **dispatcher** running its 16 sub-jobs in one request | **Six** schedules, not 21 — and two alarms, because the two failure halves are invisible to each other. Requires the 350 s idle timeout | K |

---

## F · Operator tooling, CI and Windows

These are the traps *you*, the agent, will hit. They are invisible in any AWS
documentation.

| Symptom the operator actually sees | What it really is | Fix | Class |
|---|---|---|---|
| `aws logs get-log-events` aborts with `'charmap' codec can't encode` | Any Unicode in a log line kills the CLI's Windows codepage | **PowerShell with `$env:PYTHONUTF8="1"`.** Not solvable in the Bash tool | T |
| A `node` invocation cannot find a path | Node does not understand `/c/...`; nor does `docker build /c/tmp/...` find the context | Use `C:/...` | T |
| A command chain dies at the first `cd`, with fnm noise on stderr | `cd` in an `&&` chain breaks on the fnm shim. **The fnm stderr message is noise, not a failure** | Never `cd`. Use `git -C`, `pnpm -C`, `terraform -chdir`. The Bash tool's CWD also **persists** after a `cd` — always absolute paths | T |
| A `node -e` heredoc explodes on quoting | Apostrophes inside a Bash heredoc blow through the eval wrapper | Python heredoc, or the Write tool | T |
| A dump parser silently swallows every `COPY` block and **pulls production rows into the log** | **The Bash tool's heredoc collapses `\\` to `\`**, so a check for a literal backslash-dot became a check for a dot. `node --check` passes it, because `'\.'` is legal JS | Write `String.fromCharCode(92)` instead of any backslash | T |
| A generated script reports "0 matches" and matched nothing | **Python heredocs destroy regexes** — `\\s+` became `\s`, demanding a literal backslash. A `\n` in a replacement can also collapse into a real newline and tear a template literal apart | `node --check` after any generated edit — and re-read the regex, since `node --check` will not catch a semantically wrong one | T |
| `aws logs` mangles a log-group path; `--resource-arns` with paths fail; `docker -v /w` becomes `W:/` | Git Bash / MSYS path conversion | `export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'` | T |
| …but then `git commit -F /tmp/x` reads `C:\tmp\x` — **and a `curl -o /tmp/h.json` returned a stale file from an earlier run that read exactly like a live answer** | The same flag redirects `/tmp` to `C:\tmp`. Both halves cost time, once each | Set the flag per command, never per session. Write to unique filenames | T |
| `/app` arguments to `docker.exe` turn into `C:/Program Files/Git/app` | The same MSYS conversion | `MSYS_NO_PATHCONV=1` | T |
| A dollar-quoted SQL label becomes `1DRILLS1` | **`$$` inside `sh -c` expands to the PID** | Put SQL in a file, never in an inline `sh -c` | T |
| You accuse the user of a DNS typo — wrongly | A **web-fetch summary swallowed one character** in the CNAME target | Never read DNS from a summarised source. Verify authoritatively against the nameserver | T |
| A DNS watcher reports the old provider long after delegation completed | It queried one resolver and reported that resolver's **cache** as the state of the world | Query the authoritative nameservers, old **and** new | T |
| A TXT record fix fails twice in a row | First without a separator, then with a **doubled quote** — because the provider quotes the value itself | Read the raw stored value back; do not assume your own quoting | T |
| A correctly-scoped API key is reported broken, sending you after a non-problem | The checker probed an endpoint requiring full access; the key was correctly limited to sending | Probe with an endpoint **inside** the key's scope | T |
| A CI job goes red after 3–5 s with **no log** (`BlobNotFound`) | Almost never a test failure | The reason is in `gh api repos/:o/:r/check-runs/<id>/annotations`. Here: *"The job was not started because recent account payments have failed…"* Check billing before you look at code | T |
| Preview builds die with `Resource provisioning timed out`, **9× in a row** | The Hobby plan has **one build slot**, and a production build was running in parallel | Not the database, not the code. Redeploy when the slot is free | V |
| Stacked PRs refuse to merge: *"part of a stack"* | While one PR points at another's head branch, both `gh pr merge --admin` and the plain merge endpoint refuse | Only `PUT /repos/:o/:r/pulls/:n/merge-async`, then poll. **That endpoint has no admin bypass** — it reports protection violations in the `failed` detail | T |
| Every PR blocked forever by a check nobody posts | A dead required status check, plus a review-count requirement on a solo repo | Remove the dead check. **PATCH branch protection only with a JSON body via `--input`** — `-f strict=true` is rejected as a string, 422 | T |
| A `gh` push of a workflow file fails on scopes | The ambient `GH_TOKEN` lacks the workflow scope | `env -u GH_TOKEN` before **every** such call | T |
| `gh workflow run` cannot find the workflow | It only sees workflows on the **default branch** | Give the workflow an extra `push` trigger with a path filter | T |
| `gh pr view --json mergeable` shows a stale answer right after a push | ~5 s lag | Re-query | T |
| Run-polling scripts fail | **`jq` is missing in Git Bash** | Use `gh run view --json … --jq` | T |
| `git commit` fails at husky; `pnpm type-check` dies with `ERR_PNPM_UNSUPPORTED_ENGINE` | The default Node is newer than the manifest demands | Put the pinned version first on `PATH`, or `fnm use`. Never run a type-check with a dev server running — it OOM-kills it | T |
| commitlint rejects the commit | The type list is fixed (`infra` is not one) and `subject-case` forbids a leading capital | Fix the message. **Never filter husky output away** | T |
| A commit takes 12 files the user had staged | `git commit` without a pathspec | **Commit by pathspec, ≤10 files, never `git add -A`.** Message via `-F <file>` — a PowerShell here-string piped to `-F -` is read as a pathspec | T |
| A section vanished from the end of a shared file | `git checkout --theirs <file>` during a merge, where the other side never had it | Restore separately; check file tails after `--theirs` | T |
| One commit's image is published under another commit's immutable tag — or a green run publishes nothing | **`github.sha` is the dispatch ref, not the checked-out commit** | Resolve and pin the actual checked-out SHA | T |
| The fix cannot reach production without a merge, and the merge is itself dangerous | The production publish workflow requires the commit to be contained in the default branch — but the old platform's ignore-build script filters docs and tests, **not** the changed runtime files, so merging redeploys the still-live old production hours before you leave it | Cut over on the already-measured image; merge afterwards | V |
| The pipeline probe stops working from feature branches | The GitHub environment's deployment-branch restriction | Set the restriction only at merge time | T |
| The production approval gate is unbuildable | **Required reviewers are unavailable on a private repo without the enterprise plan** | Production publishing stays a manual `workflow_dispatch`. Put a footnote in the plan rather than describing a gate that cannot exist | T |
| A GitHub environment lookup finds nothing | Environments were named `Preview` / `Production` / `staging` — **capitalisation is inconsistent and the OIDC trust `sub` is exact** | Read the exact name back from the API, and print the trust subject the roles require | T |
| `terraform` not found after install | The winget links directory is not on `PATH` | Add it | T |
| An MCP `run_script` fails on a script using `locals()` | Blocked by the sandbox | Restructure the script | T |
| Working in the main worktree fast-forwards over the user's WIP | The main worktree may sit on an old commit with modified and untracked files | **Do not touch it.** Work in a scratch worktree | T |

---

## Why these were found at all

Fifteen defects in the cutover phase across three sessions, **and not one came from
reading the code.** They came from a research fan-out, a vendor-doc lookup, a dry-run, a
self-test, or an independent counter-review. An earlier phase's own review found four
confidently-stated claims to be false, one of them a security regression.

**Four of the worst were in tooling written the same day** — a key checker that misread a
correctly-scoped key as broken, a DNS watcher that reported one resolver's cache as the
state of the world, a TXT chunker that failed twice, a data migrator that assumed the
wrong column type. Dry-run before you trust your own prose. Read the raw response, not
your expectation of it.

The most expensive *planning* defect was a single word: the plan called containerisation
a "prerequisite" when it is the largest single item of the whole move. While that word
stood, every phase cut produced a phase that could not be completed.
