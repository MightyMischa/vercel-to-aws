# 00-inventory.md — what the app takes from the platform

Nothing else in this skill works without this step. Phase 5 ("platform adapters") is
scoped entirely by what you find here, and an unscoped phase 5 is how a migration
discovers, on cutover day, that uploads point at a store it is about to switch off.

Run the probes, fill the table, get it signed off, paste it into `MIGRATION.md`. Then
start phase 0.

---

## The probes

Run these from the target repo root, **in bash** — Git Bash or WSL on Windows. They use
`grep -r`, `sed` and `2>/dev/null`; PowerShell will not run them as written.

They are deliberately over-broad: a false positive costs a minute, a false negative costs
a phase.

> **`--include` takes one glob and does not brace-expand.** `--include="*.{ts,tsx}"`
> matches a file literally named `*.{ts,tsx}` and therefore **silently returns nothing on
> every repository** — an earlier draft of this page shipped exactly that bug, and its
> effect was to report "no build-time config coupling" for an app that was full of it.
> Repeat the flag once per extension, as below.

```bash
EXT='--include=*.ts --include=*.tsx --include=*.js --include=*.jsx --include=*.mjs --include=*.cjs'

# storage
grep -rn "@vercel/blob\|vercel-blob\|BLOB_READ_WRITE_TOKEN" $EXT --include=*.json .
grep -rn "process\.cwd()\|public/uploads\|writeFile\|createWriteStream" src/ | grep -iv test

# shared state
grep -rn "@vercel/kv\|UPSTASH_REDIS_REST\|@upstash/redis\|ioredis\|node-redis" src/

# scheduling
cat vercel.json vercel.ts 2>/dev/null | grep -A5 crons
grep -rn "inngest\|trigger\.dev\|qstash\|node-cron\|BullMQ" package.json src/ | head -40

# platform SDK
grep -rn "@vercel/functions\|waitUntil\|geolocation()\|ipAddress()" src/

# edge runtime
grep -rn "runtime = 'edge'\|runtime: 'edge'\|export const runtime" src/
ls src/middleware.ts middleware.ts 2>/dev/null

# request identity
grep -rn "x-forwarded-for\|x-real-ip\|x-vercel-\|cf-connecting-ip" src/

# build-time freeze  (every name here becomes a build arg, and one image per environment)
grep -rhn "NEXT_PUBLIC_[A-Z0-9_]*" $EXT src/ | grep -o "NEXT_PUBLIC_[A-Z0-9_]*" | sort -u

# caching + images + loader  (find the config first; it may be .js, .mjs or .ts)
CFG=$(ls next.config.* 2>/dev/null | head -1); echo "config: ${CFG:-NONE FOUND}"
grep -n "cacheHandler\|incrementalCacheHandlerPath" "$CFG"
grep -n "images" -A15 "$CFG"
grep -rn "export const revalidate\|revalidateTag\|revalidatePath\|unstable_cache" src/
grep -n '"sharp"' package.json

# database — engine major on BOTH sides, not just the name
grep -n "DATABASE_URL\|DIRECT_URL\|POSTGRES_" .env.example
psql "$SOURCE_DATABASE_URL" -tAc "show server_version;"       # the side you are leaving
psql "$SOURCE_DATABASE_URL" -tAc "select extname from pg_extension order by 1;"
psql "$SOURCE_DATABASE_URL" -tAc "select rolname from pg_roles where rolname !~ '^pg_' order by 1;"

# --- the four conditional sections SKILL.md gates on step 0 -------------------
# Each of these decides whether a whole section of the playbook applies to you.
grep -rn "ROW LEVEL SECURITY\|CREATE POLICY\|rls\|row_security" prisma/migrations src/ 2>/dev/null | head
grep -rn "stripe\|STRIPE_" package.json src/ | head
grep -rn "web-push\|VAPID\|applicationServerKey\|PushSubscription" package.json src/ | head
grep -rn "totp\|otpauth\|authenticator\|twoFactor\|2fa" package.json src/ | head -20
```

**What each of the last four decides:**

| Hits | Then this applies to you |
|---|---|
| row-level security | the tenant-isolation gates in phases 3 and 6, and the probe-runs-last ordering |
| a payment provider | its webhook endpoint and live-vs-test keys in the cutover secret block |
| web push | the **keypair is a carry-over** — a fresh one silently orphans every subscription |
| TOTP / 2FA | the **encryption key is a carry-over** — a fresh one locks everyone out |

If none of the four hit, delete those sections from your plan and say so in the ledger.
That is the point of gating them.

Then, separately, list what the *platform dashboard* holds that the repo does not:
environment variables per environment, cron entries, domains and their DNS records,
storage buckets, and any integration that writes back (a marketing site, a webhook
sender, an analytics pipe).

---

## The table

| Coupling | Found? | What phase 5 owes you | Notes |
|---|---|---|---|
| Blob / object storage | | object storage + a CDN path + **a copy-and-rewrite of existing rows** | rows holding absolute provider URLs do not travel in a database dump |
| KV / Redis | | a shared store behind the same interface | then ask the multi-key question of every call site |
| `crons` in platform config | | a scheduler → one-off container runs | count them, and check which are dispatchers |
| A SaaS scheduler | | **verify it registers functions before trusting it** | see the warning below |
| `waitUntil` | | an explicit await or a queue | silent no-op off-platform; count the call sites |
| Edge runtime / middleware | | a runtime check | `gotchas.md` §C: `webpackIgnore` does **not** exclude a module from the edge bundle — only `if (process.env.NEXT_RUNTIME !== 'edge')` wrapped *directly around* the `import()` does |
| XFF parsing | | re-derive the client entry behind a CDN | couples to the cost lever — see `01-decision-tree.md` |
| `NEXT_PUBLIC_*` | | one image per environment | list every name; each becomes a build arg |
| ISR / `revalidateTag` | | a shared cache handler + a gate proving it is shared | |
| Image optimisation | | `sharp` in the image, or a loader | it will cost your own CPU |
| Local filesystem writes | | object storage | on Fargate this is broken three ways |
| Managed Postgres | | dump-restore path + schema diff | note the engine major on both sides |
| Extensions / non-standard roles in the DB | | the target will refuse some | `pg_net`, provider-specific roles |
| Secrets, per environment | | a secret store + **the carry-over analysis** | see below — this is the one that bites |
| **Peer systems that call in** | | both halves of every shared secret, changed in one window | a marketing site, a partner, an internal tool. Rotating one side alone = every submission 401s |
| **Inbound webhooks** | | a decision per sender: does the URL change? | a payment provider, a mail provider, a CI system. If the hostname does not change, most need nothing — **confirm, do not assume** |
| **Outbound integrations configured elsewhere** | | an inventory you cannot grep for | anything registered in a third-party console. Ask the person who set it up |
| Preview environments | | a decision, not a silent loss | the one genuine workflow loss |

---

## Three questions the probes do not answer

### 1 · Which secrets are carry-overs rather than randomness?

Sort every secret into two piles:

- **Generatable** — pure randomness with no issuer and nothing already encrypted with it.
  A fresh value is fine.
- **Carry-over** — something already in the database, in a user's authenticator app, in a
  browser, or in another deployment depends on this exact value. A *first creation* of one
  of these has exactly the effect of a rotation with no backfill.

The two that cannot be guarded in code, because they are uploaded rather than generated:

- **A TOTP/2FA encryption key.** Stored secrets are ciphertext under it, there is
  typically no previous-key fallback, and if 2FA is mandatory a fresh key locks everyone
  out with a per-user database write as the only break-glass.
- **A push (VAPID) keypair.** A fresh pair is internally consistent, passes every build
  check, and silently orphans every existing subscription — the browser bound the old
  public key.

Also carry-over, but recoverable: session and admin-session signing secrets (everyone is
logged out), trusted-device secrets (one extra 2FA prompt), calendar/feed token keys
(subscriptions break), and any **shared secret whose other half lives in a different
deployment** — rotating one side alone turns every inbound call into a 401.

Make the generator script **refuse** the carry-over names and exit non-zero, with an
explicit per-name override and deliberately no blanket `--force`.

### 2 · Is the thing you think runs your jobs actually running them?

Do not take this on faith, and do not infer it from the code. Open the scheduler's own
dashboard and count registered functions, per environment.

In the source migration the platform's `crons` array had been deleted on the belief that
a SaaS scheduler had taken them over. That SaaS listed **zero** functions in every
environment, production included. Nothing had run the scheduled work for weeks, and it
surfaced only because someone happened to check a merge gate.

### 3 · What does the database point at that a dump does not carry?

Run the actual counts, do not reason about it:

```sql
-- absolute URLs pointing at the platform's storage
SELECT count(*) FROM "<table>" WHERE "<col>" LIKE '%<platform-storage-host>%';
```

Check the column type first. In the source migration a media column was `jsonb`, not
`text[]`, so the obvious `unnest()` query did not run at all — and that same wrong
assumption broke the migration script written against it.

Answer counts, not opinions. Here the answer turned out to be zero, which is a fine
answer — but it was an answer, not an assumption.

---

## The sign-off

Paste the filled table into `MIGRATION.md` under "Inventory", with a line saying who
signed it off and when. From that point it is **frozen**: anything discovered later is a
new decision with its own number, not a silent widening of phase 5.

---

## What this step does not establish

It tells you what the app takes from the platform. It does not tell you what the
*platform dashboard* holds that nobody wrote down — a webhook endpoint registered
somewhere, a DNS record added by hand two years ago, an integration configured in a
third-party console. For DNS specifically there is only one way to close that gap and it
is the registrar's own zone export; see `08-cutover.md`. For the rest, ask the person who
set it up.

That is not a hypothetical. The source migration's own cutover page closes by naming this
exact hole: *"everything still pointing at the old platform — blob URLs, a peer system's
shared secret, a webhook you did not inventory — is found by looking, not by a green
health check."* The last three rows of the table above exist because of it. A grep cannot
find a URL that lives in someone else's console, so the inventory has to end with a
conversation, not a command.
