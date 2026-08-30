# AWS phase 6 — production bring-up and cutover

Companion to `aws-staging-db-runbook.md`. That one is how the staging
environment is operated; this one is the ordered path from an empty production
account to `app.example.com` being served from AWS, and the decisions behind the
order.

Everything here that says **OPERATOR** is a step the agent cannot do: a
`terraform apply`, a DNS record, a secret value, or a GitHub environment
setting. They are collected in §1 so they can be handed over in one go rather
than one at a time across a day.

Account `111111111111`, Region `eu-central-1`, profile `acme-prod-tf`.
`aws sso login --profile acme` refreshes it; `InvalidGrantException` means the
four hours are up.

---

## 0 · Decisions taken, so they are not re-litigated

| # | Decision | Consequence |
|---|---|---|
| D1 | Scheduled jobs run from **EventBridge Scheduler → ECS RunTask**, not from Inngest | The 21 cron schedules come back. The Inngest **reminder** pipeline (event reminders, RPE nudges, CRM task reminders, assigned-training reminders) stays dark: it is event-driven with `sleepUntil`/`cancelOn`, which no scheduler can express. That is phase 7. |
| D2 | Cutover window: when P0–P7 are green | No date is being planned toward; the schema diff (P5) is the one genuinely unknown cost. |
| D3 | `app.example.com` moves to **Route 53**, started immediately and in parallel with P3/P4 | Removes the CAA blocker permanently and makes every future DNS record Terraform-managed. It is also the longest-lead item in the phase: an NS change propagates for up to 48 hours, so it must not sit next to the cutover. The record set comes from the All-Inkl export, never from probing. |
| D4 | Prod RDS `db.t4g.small`, Single-AZ, `task_count = 2` | Multi-AZ is an in-place flag, so it can be promoted later without moving the endpoint or the data. |
| D5 | **P5 runs locally, now**, without waiting for the AWS environment | `scripts/aws/schema-drift-report.mjs` reproduces the migrated schema in a throwaway container and compares it against a read-only dump of production. The one genuine unknown in the phase is answered days before it can block anything, and three dependencies leave the critical path: the prod account existing, the legacy host's firewall admitting a per-task public IP, and a temporary secret holding the legacy connection string. |
| D6 | **Vercel is switched off immediately** after the cutover | Deliberate, and it changes what stage 2's rollback IS. See §10. |

### Why ACM's CAA problem is real, and why Route 53 ends it

`app.example.com` is a CNAME to `abc123def456.vercel-dns-017.com`, and CAA
lookups follow CNAMEs (RFC 8659 §3). That target publishes four `0 issue`
records — `pki.goog`, `sectigo.com`, `letsencrypt.org`, `globalsign.com` — and
none of the four names ACM is authorised by. `example.com` itself publishes **no**
CAA at all (verified 2026-08-28: a CAA query returns the SOA, i.e. NXRRSET).

ACM checks CAA **at renewal as well as at issuance** — AWS lists a failed CAA
check as one of three causes of failed managed renewal, and the check runs 45 to
60 days before expiry. So this is not a one-off hurdle to step over and forget;
whatever the name resolves to has to keep authorising `amazon.com` for as long
as the certificate is in use. After the cutover it does: the name is a CNAME to
`*.cloudfront.net`, which authorises `amazon.com`. The exposure is only the
window between requesting the certificate and moving DNS — which is exactly what
the Route 53 move removes, because in Route 53 the name becomes an ALIAS A
record and CAA resolves against the CAA-free `example.com`.

---

## 1 · OPERATOR — everything that needs you, in one block

### 1.1 The production third-party secrets

Put them in **one file outside the repository**, `C:\tmp\prod-secrets.env`, one
`NAME=value` per line. `#` comments and blank lines are ignored; the value is
everything after the first `=`, so `=` inside a value is fine; surrounding
quotes are stripped.

Upload with:

```powershell
$env:AWS_PROFILE = "acme-prod-tf"
node scripts/aws/upload-app-secrets.mjs prod C:\tmp\prod-secrets.env
```

It never prints a value, and it **leaves an existing secret alone** unless you
pass `--overwrite`. Add `--dry-run` first if you want to see the plan. Delete the
file afterwards.

**Required — the environment is wrong without them:**

| Name | Why it is required | Fails as |
|---|---|---|
| `STRIPE_SECRET_KEY` | Billing | throws on first use |
| `STRIPE_WEBHOOK_SECRET` | Billing webhooks | throws on first use |
| `RESEND_API_KEY` | All transactional mail | throws on first send |
| `TURNSTILE_SECRET_KEY` | Register, forgot-password, admin login, demo | **throws on every submit** while `/api/health` stays green |
| `VAPID_PRIVATE_KEY` | Web push | push silently dead — **and it must be TODAY's key, see below** |
| `ANTHROPIC_API_KEY` | Every AI route | throws on first use |

**Optional, upload if you have them:** `SENTRY_DSN`, `VAPID_SUBJECT` (code
defaults to `mailto:push@example.com`), `RESEND_WEBHOOK_SECRET`,
`INNGEST_EVENT_KEY` + `INNGEST_SIGNING_KEY`.

**Do NOT upload:** `UPSTASH_REDIS_REST_URL` / `_TOKEN` (prod uses Valkey),
`LINEAR_API_KEY` (ops script only), `E2E_RATE_LIMIT_BYPASS_SECRET` (a rate-limit
bypass; inert in prod, but it has no business being in a prod secret store).

Stripe: the webhook endpoint URL does **not** change — `app.example.com` stays
`app.example.com`, only what serves it changes. Same live keys, same signing
secret, no Stripe-side change needed at cutover.

### 1.1b The six carry-over secrets — corrected 2026-08-29

**The paragraph that used to stand here was wrong, and it would have cost the
cutover.** It said the thirteen generated secrets are "pure randomness" and
therefore not the operator's problem. Seven of them are. Six are not: production
is not a green-field environment, it inherits a database that is about to be
restored and a marketing site that is already live, and a *first creation* of
these six has exactly the effect of a rotation with no backfill.

The sharp one is `TOTP_ENCRYPTION_KEY`. `User.totpSecret` and
`AdminUser.totpSecret` hold AES-256-GCM ciphertext (`prisma/schema.prisma:1207`
and `:3772`); `decryptTOTPSecret` derives its key from that variable
(`src/lib/totp.ts:184`) and twelve route files depend on it. There is no
previous-key fallback. Admin 2FA is mandatory, so a fresh key locks every admin
out, and the documented break-glass is a per-admin `UPDATE`.

`create-app-secrets.mjs prod` now **refuses** these six and exits 1 rather than
generating them. Take today's values from the Vercel production environment and
put them in `C:\tmp\prod-secrets.env` alongside the third-party credentials:

| Name | Fresh value would… | Reversible? |
|---|---|---|
| `TOTP_ENCRYPTION_KEY` | orphan every enrolled authenticator | no — re-enrollment only |
| `CALENDAR_TOKEN_KEY` | invalidate every subscribed iCal feed | no — inert today, `src/lib/secret-crypto.ts` has no importers |
| `MARKETING_INBOUND_SECRET` | make example.com's lead submissions 401 | yes — update both halves |
| `JWT_SECRET` | log every user out at cutover | yes — they log back in |
| `ADMIN_JWT_SECRET` | log every admin out at cutover | yes |
| `TRUSTED_DEVICE_SECRET` | void every 30-day trusted-device cookie | yes — one extra 2FA prompt |

The bottom three are a decision rather than a defect: a forced re-login is
acceptable, **but only if `TOTP_ENCRYPTION_KEY` carried over** — otherwise users
are logged out and then cannot pass 2FA to get back in. Decide them together.

If a fresh value really is wanted, the guard takes `--allow-fresh <NAME>`, one
name at a time. There is deliberately no blanket `--force`.

### Decided 2026-08-29: all six are rotated, not carried over

Vercel will not give them back. The 42 values that matter are **sensitive**
environment variables -- write-only by design, hidden from `vercel env pull`
(they come back as `NAME=""`) and from the dashboard. Only 38 of 80 pull with a
value, and the ones that do are the older entries that also target Development.
So carrying over was never actually available, and the operator chose rotation.

What that costs, in order of who notices:

| Rotated | Effect |
|---|---|
| `TOTP_ENCRYPTION_KEY` | **every enrolled authenticator stops working.** Announce it. |
| `JWT_SECRET`, `ADMIN_JWT_SECRET` | everyone is logged out once |
| `TRUSTED_DEVICE_SECRET` | one extra 2FA prompt per device |
| `MARKETING_INBOUND_SECRET` | example.com's lead posts 401 until it gets the same new value |
| `CALENDAR_TOKEN_KEY` | nothing: `src/lib/secret-crypto.ts` has no importers |

**The 2FA rotation is survivable, and that is worth stating precisely** because
it decides whether this is an announcement or an outage. Backup codes are
bcrypt-hashed, NOT encrypted with this key, and
`POST /api/admin/auth/2fa/verify` branches cleanly: the backup-code path never
calls `decryptTOTPSecret`. So:

- authenticator codes fail — and fail as a **500**, because `decryptTOTPSecret`
  is called unguarded; it is not a friendly "wrong code"
- **backup codes still log you in**
- re-enrolment then works normally: `setup` writes `pendingTotpSecret` with the
  NEW key and `verify-setup` reads it back with the same one
- anyone who has lost both authenticator and backup codes needs the documented
  break-glass `UPDATE "AdminUser" SET "totpEnabled" = false`

So before the cutover: tell every user with 2FA to have their backup codes to
hand, and expect a support tail from the ones who do not.

`MARKETING_INBOUND_SECRET` is the one rotation with a second party. The script
never prints a value, so read it back once and set the same string on
example.com in the same window:

```powershell
aws secretsmanager get-secret-value --region eu-central-1 `
  --secret-id acme/prod/MARKETING_INBOUND_SECRET --query SecretString --output text
```

### The third-party keys are a different question

An API key does not have to be "the production one", it only has to work, and
the issuer is the authority on that. `C:	mperify-provider-keys.mjs` asks each
one read-only (Anthropic models, Resend domains, Stripe customers, Turnstile
siteverify with a deliberately invalid token) and never prints a key. Two
answers there are worth more than a pass/fail: Resend reports which domains the
key may send from -- a key scoped elsewhere authenticates perfectly and silently
drops real mail -- and Stripe reports whether the key is LIVE or TEST.

`STRIPE_SECRET_KEY` and `STRIPE_WEBHOOK_SECRET` are absent from Vercel
production altogether, so confirm whether billing is live at all before treating
them as required.

`VAPID_PRIVATE_KEY` needs no decision: the local `.env` copy was **proved** to be
production's. A VAPID pair is P-256, so the public point derives from the private
scalar, and the derived value matches the `NEXT_PUBLIC_VAPID_PUBLIC_KEY` that
Vercel does return (`C:	mperify-vapid.mjs`). Push subscriptions survive.

The other seven *are* free randomness and were created on 2026-08-29:
`TOTP_TEMP_SECRET`, `ADMIN_TOTP_TEMP_SECRET`, `IMPERSONATION_SECRET`,
`INTERNAL_API_SECRET`, `CRON_SECRET`, `TELEMETRY_HMAC_SECRET`,
`DATABASE_APP_PASSWORD`. The first three sign short-lived tokens, the next two
are shared only between components that both move to AWS, the telemetry
pseudonym already rotates at the UTC month boundary, and the last one belongs to
a database role that does not exist yet.

**The VAPID pair is a seventh carry-over value, and it hides in §1.1 + §1.2.**
The browser binds a push subscription to the `applicationServerKey` it was
created with (`src/hooks/useWebPush.ts:80`), and those subscriptions come across
in the restored database. A *fresh* VAPID pair is therefore internally
consistent, passes every check the build makes, and silently orphans every
existing subscription — the push service rejects a JWT signed by a key the
subscription was not created against. So `VAPID_PRIVATE_KEY` (§1.1) and
`NEXT_PUBLIC_VAPID_PUBLIC_KEY` (§1.2) must be **today's production pair**, not a
newly generated one that merely matches itself. This one cannot be guarded by
`create-app-secrets.mjs`, because it is uploaded rather than generated.

**Unrelated gap found the same way:** `TEAM_FUND_IBAN_KEY` (`getIbanKey()`,
`src/lib/secret-crypto.ts:145`) appears in neither `create-app-secrets.mjs`, nor
the module's `secret_names`, nor `.env.example`. It is inert today because that
module has no importers, so it is not a cutover blocker — but it throws the
first time anything wires `TeamFund.bankIban` up.

### 1.2 The `Production` GitHub environment variables

It currently has **zero** variables (`staging` has three). These are variables,
not secrets — they are inlined into the client bundle at build time and are
public by construction, and masking them would hide the misconfiguration the
build checks exist to catch.

Repository → Settings → Environments → Production → Environment variables:

| Name | Value | Required |
|---|---|---|
| `NEXT_PUBLIC_APP_URL` | `https://app.example.com` | yes, and asserted verbatim by the workflow |
| `NEXT_PUBLIC_MARKETING_URL` | `https://example.com` | yes |
| `NEXT_PUBLIC_VAPID_PUBLIC_KEY` | the public half of `VAPID_PRIVATE_KEY` | yes |
| `NEXT_PUBLIC_TURNSTILE_SITE_KEY` | the site key paired with `TURNSTILE_SECRET_KEY` | yes |
| `NEXT_PUBLIC_API_URL` | only if the Capacitor builds need it | no |
| `NEXT_PUBLIC_IN_APP_TOURS` | tour surface flag | no |

`ecr-publish-prod.yml` **fails** rather than warns if any of the four required
ones is missing, and greps the built bundle for the `staging.invalid`
placeholder. That is deliberate: `NEXT_PUBLIC_*` is baked in at build time, so a
wrong value produces an immutable image that passes every other gate and emits
links to a host that does not serve it.

### 1.3 The All-Inkl zone export

Needed before anything can move to Route 53. In the All-Inkl KAS panel, export
the full `example.com` zone (or screenshot every record). Do not let the record
set be reconstructed from DNS probing — probing finds what you already know to
ask for, and the ones that matter are the ones you would not think of.

What probing already found, so it can be checked against the export:

| Name | Type | Value |
|---|---|---|
| `example.com` | A | `216.198.79.1` (Vercel apex) |
| `example.com` | MX 10 | `mail.registrar.example` |
| `example.com` | TXT | `v=spf1 a mx include:spf.registrar.example include:amazonses.com ~all` |
| `example.com` | TXT | `google-site-verification=wLLcCAftzB-…` |
| `_dmarc.example.com` | TXT | `v=DMARC1;p=none;rua=…example.com;…` |
| `resend._domainkey.example.com` | TXT | DKIM public key |
| `send.example.com` | MX 10 | `feedback-smtp.eu-west-1.amazonses.com` |
| `www.example.com` | CNAME | `def456abc789.vercel-dns-017.com` |
| `app.example.com` | CNAME | `abc123def456.vercel-dns-017.com` |
| `app-staging.example.com` | CNAME | `ka-0123456789abcdef0123456789abcdef.ecs.eu-central-1.on.aws` |

`example.com` publishes no CAA. Miss `resend._domainkey` or `send.example.com` and
transactional mail breaks silently; miss the MX and inbound mail stops.

### 1.4 Every `terraform apply`

The agent cannot run them — the auto-mode classifier blocks `apply` regardless of
consent. Plans are produced and handed over; you run them.

---

## 2 · Order of work, and where it stands

| Package | State |
|---|---|
| P0 · finish staging | PR #384 merged (`d16f4a65d`). Image built. **Rollout pending an apply.** |
| P1 · scheduled jobs | Built (`feat/aws-phase6-prod`). Proven on staging first, then copied to prod. |
| P2 · prod build pipeline | Built: `.github/workflows/ecr-publish-prod.yml`. Needs §1.2. |
| P3 · prod infrastructure | `bootstrap` → `platform` → `env`. Account is empty; see §3. |
| P4 · prod secrets | Needs §1.1. |
| P5 · migrations and schema diff | The one genuine unknown. |
| P6 · data and gates | Dump-restore, then the four gates inside the VPC. |
| P7 · DNS and certificate | Route 53 migration; see §0. |
| P8 · cutover | Two stages, each with a written rollback. |

---

## 3 · P3 — the prod account is empty, and the order is mandatory

Verified 2026-08-28 against `111111111111`: no state bucket, no ECR repository,
no OIDC provider, no KMS alias `acme*`, no secrets. So
`terraform/prod/README.md`'s apply order is a prerequisite chain, not a
preference, and `terraform apply` of `prod/env` run today fails on its very first
`terraform_remote_state` read.

`bootstrap` → `platform` → `env`, and between `platform` and `env` two things
must have happened: the thirteen generated secrets must exist, and the three
`prod-<sha>` images must be in ECR.

**The first apply of `env` is two applies.** Both one-off task definitions are
created by the same apply that creates the web service, but `/api/health` is a
readiness probe that answers 503 while Postgres is unreachable — which, on a
database with no migrations and no `acme_app` role, it always is. The exact
two-step sequence is in `terraform/prod/README.md` §3.

### Two traps that are already handled, recorded so nobody re-checks them

- **CloudFront `Comment` ≤ 128 characters.** Audited: the longest comment
  anywhere in `terraform/` is 90. The 144-character one that failed a staging
  apply was fixed in the shared module.
- **Em dashes in strings that reach an AWS API.** Audited: zero occurrences in
  `terraform/prod/*.tf`, and none anywhere in a string that reaches an AWS API.
- **`optional_secret_names` must be empty on the first apply.** It is (`[]`),
  and that is the one place prod deliberately diverges from working staging. Set
  it only after §1.1 has run and `describe-secret` resolves each name.

---

## 4 · P6 — the gate ordering that would have taken production down

`scripts/aws/rls-cross-tenant-probe.mjs` used to end its cleanup with
`ALTER ROLE acme_app WITH NOLOGIN PASSWORD NULL`, unconditionally. Correct on
a fresh environment, where the role never had a credential. Destructive on a
live one: it discards the password the running web tasks authenticate with,
Secrets Manager keeps a valid-looking value, Terraform reports nothing, and the
only symptom is failed database connections in the task logs.

Phase 6 runs this probe **after** the data restore and after
`bootstrap-app-role.mjs`, so the old behaviour would have broken production at
the last gate before cutover.

It now borrows the real credential when `DATABASE_APP_PASSWORD` is present — the
`acme-dbtools-prod` task definition injects it — and restates it in the
cleanup, so a probe that fails halfway still leaves the role usable. **A
hand-built RunTask override that drops that variable still has the old
behaviour.**

The four gates, all inside the VPC via the `dbtools` family:

```
node scripts/check-rls-coverage.js
node scripts/check-app-role-grants.js
node scripts/check-migration-preflight.js
node scripts/aws/rls-cross-tenant-probe.mjs
```

Acceptance for the last one: 4/4 expectations held — own club row visible,
cross-tenant row returns **0 rows**, cross-tenant write refused by `WITH CHECK`.

---

## 5 · Scheduled jobs (P1) — what was built and how to prove it

Six EventBridge schedules, not twenty-one. `run-daily` is a dispatcher that fans
out to its sixteen sub-jobs inside one request, which is one Fargate launch
instead of sixteen and keeps the telemetry pair in its required order — the raw
purge must not run before the rollup that reads those rows.

| Schedule | EventBridge | Unix |
|---|---|---|
| `run-daily` | `cron(0 3 * * ? *)` | `0 3 * * *` |
| `run-weekly` | `cron(0 0 ? * MON *)` | `0 0 * * 1` |
| `auto-scoring-requests` | `cron(0 4 * * ? *)` | `0 4 * * *` |
| `cleanup-ai-cache` | `cron(0 5 * * ? *)` | `0 5 * * *` |
| `db-role-check` | `cron(0 6 * * ? *)` | `0 6 * * *` |
| `enrich-sentry-linear` | `cron(0 7 * * ? *)` | `0 7 * * *` |

EventBridge cron has **six** fields and numbers weekdays with Sunday = 1, so a
Unix expression pasted in unconverted lands on the wrong day with nothing to
notice it. Both forms are carried in `var.cron_schedules` and the module
validates the field count.

**Why not an EventBridge API destination**, which would have needed no container
at all: API destinations impose a hard **five-second** client-execution timeout
on the endpoint, and `run-daily` budgets 300 s. Every invocation would time out
and then be retried up to 185 times against a job that was still running.

**Why two alarms.** Scheduler considers a schedule delivered the moment RunTask
accepts it, so a task that exits 1 is invisible to every Scheduler metric — and
`run-daily` answers HTTP **200** with a `summary.failed` count rather than an
error status, so a night where all sixteen jobs failed looks identical to a clean
one. `scripts/aws/run-cron-job.mjs` therefore prints a literal `FAILED` token
that a log metric filter alarms on, and `TargetErrorCount` covers the separate
case where nothing started at all. Subscribe an address with
`-var ops_alert_email=…` and confirm the mail AWS sends.

Proof, without waiting for the clock: `terraform output cron_verify_commands`
prints the four commands — list the schedules, read one back, fire one now with
the same overrides the schedule uses, and read the job's own log line out of
`/acme/<env>/cron`. Reading PowerShell logs needs `$env:PYTHONUTF8="1"`, and
the stream is still empty for a few seconds after the task stops.

---

## 6 · Two silent failures found and fixed on the way

- **`EMAIL_PROVIDER` was set nowhere in this tree**, and `src/lib/email.ts`
  defaults it to `console`. On ECS that means the environment starts,
  `/api/health` stays green, and every invitation, password reset and RSVP mail
  is written to a log line instead of being sent — uploading `RESEND_API_KEY`
  does not change it. It affected staging and would have affected production
  from the first minute. It is now derived from `optional_secret_names`, so the
  transport flips to `resend` in the same apply that injects the key and can
  never be on without it.
- **`inngest_secrets_uploaded` defaulted to `false`** while the applied staging
  service already carried both secrets. Every plan was non-empty, and the next
  apply would have stripped them from the running task unless the operator
  remembered a `-var` flag. The default now follows reality.

---

## 7 · Proofs, not assertions

Everything below was executed, not reasoned about. Recorded so the next operator
does not repeat it, and so a later change that breaks one of them is visible as a
change rather than a discovery.

**The failure alarm actually matches.** A CloudWatch filter pattern is a literal
substring match over the raw line, and `[` / `]` are meaningful in the
space-delimited form, so `"[run-cron-job] FAILED"` could plausibly have matched
nothing and left the alarm permanently in OK. `test-metric-filter` settles it
without a deployment:

```bash
aws logs test-metric-filter --filter-pattern '"[run-cron-job] FAILED"' \
  --log-event-messages \
  '[run-cron-job] FAILED {"job":"db-role-check","ok":false,"httpStatus":401}' \
  '[run-cron-job] OK {"job":"db-role-check","ok":true,"httpStatus":200}'
```

Result: one match, `eventNumber: 1`. The OK line does not match.

**The runner turns a bad answer into an exit code.** Against staging with a
deliberately wrong secret:

```
[run-cron-job] FAILED {"job":"db-role-check","url":"https://app-staging.example.com/api/cron/db-role-check","ok":false,"httpStatus":401,"durationMs":157}
exit=1
```

and the three misconfiguration paths (no argument, a slug containing `../`, no
`CRON_SECRET`) all exit 2 without making a request.

**The scheduler resource shape is right for provider 6.62.** Read out of
`terraform providers schema -json` rather than from memory: `target` carries
`arn`, `input` and `role_arn` as attributes and `ecs_parameters` /
`retry_policy` as blocks; `ecs_parameters` carries `task_definition_arn`,
`launch_type`, `task_count` and a `network_configuration` block. Container
command overrides travel in `target.input` as
`{"containerOverrides":[{"name":…,"command":[…]}]}` — the shape AWS documents for
the templated ECS RunTask target.

**The drift report's section 3 genuinely sees the security model.** Both halves
of the self-test matter. Run against itself, all three sections come out empty,
so the pipeline does not invent drift. And the schema dump it compares is not
blind: a `pg_dump --schema-only` of the freshly-migrated database contains

```
CREATE POLICY        115
ROW LEVEL SECURITY   218
GRANT                495
```

`--no-acl` is the obvious flag to pass to a schema dump, and it would have
dropped all 495 GRANT lines without a word - leaving a report that looks
thorough and cannot see half of what "did production receive the RLS wave
migrations" means. It is deliberately not passed, and the clone container seeds
`acme_app`, `acme_migrator` and `acme_readonly` first so production's dump
replays verbatim rather than aborting on the first grant.

**CAA, measured.** `example.com` CAA → NXRRSET (the SOA comes back).
`app.example.com` → CNAME to `abc123def456.vercel-dns-017.com`, which
publishes exactly four CAA records: `pki.goog`, `sectigo.com`,
`letsencrypt.org`, `globalsign.com`.

**The production account is empty.** `list-buckets`, `describe-repositories`,
`list-open-id-connect-providers`, `list-aliases` for `alias/acme*` and
`list-secrets` all return nothing under `acme-prod-tf`.

**`terraform/prod/bootstrap` plans clean:** 9 to add, 0 to change, 0 to destroy.

---

## 8 · The applies, in order

### 8.1 Staging: roll out the phase-5 fixes and the schedules (P0 + P1)

One apply does both. Pass **all three** image tags — the defaults point at an
older sha, and a pruned image gives about two minutes of PENDING, then STOPPED,
with an empty log stream and the reason only in `describe-tasks`.

```bash
export AWS_PROFILE=acme-staging-tf
# Published 2026-08-28 from feat/aws-phase6-prod (branch tip); all three tags
# verified in ECR, and the plan re-run against exactly these three.
# This tag carries the codex-review fixes to run-cron-job.mjs and to the RLS
# probe, both of which live in the dbtools image - an earlier tag does not.
S=3e20de61391dc99048bde9fcf758791d7ef2c29a
terraform -chdir=terraform/staging/env apply \
  -var web_image_tag=staging-$S \
  -var migrate_image_tag=staging-$S-migrate \
  -var dbtools_image_tag=staging-$S-dbtools
```

Expected shape: **15 to add, 2 to change, 0 to destroy.** The 15 are the cron log
group, the cron task definition, the SNS topic, six schedules, the schedule
group, the scheduler role and its policy, and the two alarms. The two changes are
the web service (new image, plus `TURNSTILE_SECRET_KEY` and `EMAIL_PROVIDER`) and
a CloudFront origin re-read that follows from it.

Add `-var ops_alert_email=<address>` to get the alarms delivered; AWS then sends
a confirmation mail that has to be clicked.

Acceptance, in order:

```bash
# P0 - the phase-5 fixes are live
curl -s https://app-staging.example.com/api/health          # version = staging-$S
curl -s -o /dev/null -w '%{http_code}\n' https://app-staging.example.com/api/demo
curl -s https://app-staging.example.com/auth/register | grep -c turnstile
curl -s -o /dev/null -w '%{http_code}\n' -X POST \
  https://app-staging.example.com/api/auth/forgot-password \
  -H 'Content-Type: application/json' -d '{"email":"nobody@example.com"}'
# and the log grep that must come back empty:
#   ioredis is unavailable on the Edge runtime

# P1 - the schedules exist, and one of them ran
terraform -chdir=terraform/staging/env output -raw cron_verify_commands
```

The last output prints four commands: list the schedules, read one back with its
expression and override, fire one immediately with the same overrides the
schedule uses, and read the job's own line out of `/acme/staging/cron`. On
PowerShell set `$env:PYTHONUTF8="1"` first, and give the log stream a few seconds
after the task stops — it is empty at first and that reads like "the job printed
nothing".

Two things Terraform does not own and that do not come back from an apply, per
the staging runbook: the ALB's 350 s idle timeout, and the listener rule's host
header list. Check both if the service was recreated rather than updated.

### 8.2 Production: bootstrap (P3, step 1)

Local state on this one apply only, then migrated. The plan is 9 to add.

```powershell
$env:AWS_PROFILE = "acme-prod-tf"
terraform -chdir=terraform/prod/bootstrap init
terraform -chdir=terraform/prod/bootstrap apply
# then, from inside that directory:
Move-Item backend.tf.example backend.tf
terraform init -migrate-state
```

`terraform/prod/bootstrap/README.md` carries the verification and the
`Remove-Item` of the local state files, which must happen only after the S3
listing shows the state object.

---

## 9 · P5 — the schema diff, and why it is the only real unknown

Production's migration history has been hand-applied since June 2026. So the new
RDS, built by replaying `prisma/migrations` from empty, is not guaranteed to
match the database whose data is about to be restored into it. If it does not,
the restore fails or, worse, half-succeeds.

The precedent is `aws-staging-schema-drift-2026-08-27.sql`: staging, freshly
migrated, differed from the datamodel by 20 statements — one table created by
raw SQL in the RLS waves, and 19 indexes added by hand-written migrations that
were never reflected back into `schema.prisma`. All additive from the database
side, so nothing could hit `relation does not exist`. **That artefact compares
the datamodel to a fresh database. The comparison phase 6 still owes is prod
against that fresh database, and it is a different question.**

### The direction that matters

```
prisma migrate diff --from-url "$FRESH" --to-url "$LEGACY" --script
```

reads "SQL that would turn the freshly-migrated schema into production's". Every
statement it emits is something production has that replaying the migrations
does **not** produce — i.e. exactly the hand-applied drift, and exactly what a
data-only restore would trip over. Run the reverse as well; a statement there is
something the migrations produce that production never got, which is a different
and less dangerous class.

### Where it can run, and the one thing to settle first

Both URLs have to be reachable from one place, and there is only one such place:
the new RDS instance lives in private subnets, so nothing outside the VPC can
reach it. That leaves the `acme-dbtools-prod` task, which has a public IP (no
NAT gateway) and can therefore also reach the legacy host — **if** that host's
firewall lets an AWS address in. `203.0.113.10:5434` is currently allowlisted for
specific origins; settle that before the day, not during it.

Do not pass the legacy connection string as a RunTask environment override: it
would land in the RunTask API call and from there in CloudTrail. Upload it as a
temporary secret instead, reference it the way the task definition references the
others, and delete it afterwards:

```bash
printf 'LEGACY_DATABASE_URL=postgresql://…\n' > C:/tmp/legacy.env
node scripts/aws/upload-app-secrets.mjs prod C:/tmp/legacy.env
# … run the diff …
aws secretsmanager delete-secret --secret-id acme/prod/LEGACY_DATABASE_URL \
  --force-delete-without-recovery
```

### Acceptance

A committed artefact, `docs/operations/aws-prod-schema-drift-<date>.sql`, with
one sentence of judgement per statement. **Assess, do not blindly align** — some
drift is production having something the migrations should also produce (fix the
migration), some is production carrying something dead (drop it deliberately),
and some is an index that only matters under production's data volume. A clean
diff makes the rest of the cutover boring; a dirty one is a day of its own.

---

## 10 · P8 — the rollback, written before the cutover rather than during it

Two stages, and they fail back differently. Writing this down beforehand is the
point: the moment either stage is in trouble is the worst moment to be working
out what the undo is.

### Stage 1 — data

`pg_dump` from the current production database, restore into the prod RDS, point
`DATABASE_URL` at it. Nothing user-visible has moved yet: `app.example.com` still
resolves to Vercel, which still talks to the old database.

**Rollback:** none needed. The old database is untouched and still serving. The
new one is simply a copy that nobody is reading. Abandoning stage 1 costs
nothing but the restore time.

**The one thing that makes this irreversible** is writes landing in the new
database while the old one is still live, or the reverse. So the restore happens
in a window where the application writes to exactly one of them, and the switch
is a single change, not a gradual one.

### Stage 2 — DNS, and what "roll back" means once Vercel is off

`app.example.com` moves to the CloudFront distribution. Then the ten origin
isolation steps from `terraform output origin_lockdown_commands`, and only after
those may `TRUST_CLOUDFRONT_VIEWER_ADDRESS` be turned on — at `hops = 1` an
unlocked origin lets anyone who reaches the ALB directly write their own
rate-limit key.

**Vercel is switched off immediately after the cutover (D6). That is a decision,
and its consequence is that stage 2's rollback is no longer a DNS record.** It
becomes:

1. Redeploy the Vercel project (the git integration still builds it; nothing was
   deleted from the repository).
2. Restore the Vercel environment variables, including `DATABASE_URL` pointing
   back at the old database.
3. Point `app.example.com` back at Vercel.
4. Reconcile whatever was written to the AWS database in the meantime. **This is
   the part with no tooling.** There is no reverse sync.

Minutes-to-hours, not seconds, and step 4 has no automatic answer. Which is the
real argument for making the go/no-go decision on the acceptance checks BEFORE
switching Vercel off, rather than treating "turn Vercel off" as part of the
cutover itself. Nothing forces those two to be the same action.

**Acceptance before Vercel goes off:**

```bash
curl -s https://app.example.com/api/health          # status ok, db ok, rateLimitStore ok, two taskIds
# a login that succeeds, and one mutating route that writes and reads back
```

Plus: the ALB answers nothing that did not come through CloudFront (step 7 of
the lockdown expects a TIMEOUT, and a 200 there means steps 4-5 did not take).

### The uploaded files are not in the dump — found 2026-08-29

`pg_dump` moves the rows. It does not move what the rows point at, and for one
of the two upload callers that is a file living in Vercel's storage.

`src/lib/storage/object-store.ts` takes a per-caller `fallback` for the time
before `UPLOADS_BUCKET` exists, and the two callers chose differently:

| Caller | Fallback | Columns | Where today's files are |
|---|---|---|---|
| `POST /api/drills/[drillId]/upload` | `vercel-blob` | `Drill.thumbnailUrl`, `Drill.mediaUrls[]` | **Vercel Blob, referenced by absolute `*.vercel-blob.com` URLs** |
| `POST /api/teams/[teamId]/upload` | `local-fs` | `Team.logo`, `Team.banner` | the Vercel container filesystem — ephemeral, so already gone |

The module says so itself: the Blob fallback "returns the absolute blob URL it
has always returned, because rows written before the cutover hold absolute URLs".
That is correct application behaviour and it is why `*.vercel-blob.com` is still
in the CSP (`src/lib/csp.ts:107`) — but it means **the restored production
database keeps pointing at Vercel for every drill image and video.**

**This collides with D6.** Switching Vercel off immediately after the cutover
takes the Blob store with it, and every one of those URLs becomes a 404 that no
rollback step in this section restores. Nothing in this runbook copies them.

Before the cutover, decide and then do one of:

1. **Copy and rewrite** — enumerate the Blob store, copy each object to
   `uploads/drills/…` in the prod bucket, and `UPDATE` the two columns to the
   relative `/uploads/…` form the S3 path already returns. The only option that
   makes D6 safe. No tooling exists yet; it is a script plus one migration.
2. **Keep the Blob store alive** past the cutover and retire it separately. Cheap,
   but it means Vercel is not actually off on cutover day, which is the thing D6
   asserts.
3. **Accept the loss** — deliberately, having looked at how many rows are
   affected: `SELECT count(*) FROM "Drill" WHERE "thumbnailUrl" LIKE '%vercel-blob%'
   OR EXISTS (SELECT 1 FROM unnest("mediaUrls") u WHERE u LIKE '%vercel-blob%');`

`Team.logo` / `Team.banner` need no decision: those files are already lost on
every Vercel deploy, so the rows 404 today and will 404 identically on AWS.

### What does not roll back at all

The Route 53 delegation. Once the registrar points at AWS nameservers,
propagation is up to 48 hours in each direction, so the zone migration is not
part of the cutover window and must be finished and verified well before it.
That is why D3 puts it in parallel with P3/P4 rather than next to P8.
