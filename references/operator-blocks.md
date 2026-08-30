# operator-blocks.md — what only a human can do

An agent cannot run a `terraform apply`, create a DNS record, choose a secret value, or
change a repository environment setting. Those steps are unavoidable, and the mistake is
handing them over **one at a time across a day**: the human waits, the agent waits, and
the phase takes three times as long as the work in it.

So collect them. Emit the block for a phase **at the start of that phase**, in one
message, in the order they will be needed, each with what it unblocks. The source
runbook does exactly this — *"they are collected in §1 so they can be handed over in one
go rather than one at a time across a day"* — and it is the single change that made a
week-long migration workable.

**Phase 6 is the one exception, and the reason is the nameserver delegation.** It
propagates for up to 48 h each way, so its block goes out **several days before the
cutover window**, not at the start of the phase's work. That is why it is the only block
below split by time — a *days before* half and an *on the day* half. Everywhere else,
start of phase.

---

## The template

Paste this at the start of each phase, filled in:

```markdown
## OPERATOR — phase <n>

Everything here needs you. Nothing after it can start.

1. <action>  →  unblocks <what>
   <exact command or exact value needed>
2. …

Estimated: <n> minutes. Tell me when each is done, or all at once.
```

Two rules for the block:

- **Exact commands, not descriptions.** "Apply the platform root" is a request for a
  guess. `terraform -chdir=terraform/<env>/platform apply` is a step.
- **Say what each one unblocks.** It changes how the human sequences them when they only
  have ten minutes.

---

## Phase 0 — landing zone

The most operator-heavy phase in the whole migration, and the one with the most
irreversibles.

1. **Email aliases** for every account, on a domain you control, routed to a distribution
   list rather than a person. → unblocks account creation, and **irreversibly: account
   emails cannot be changed afterwards.**
2. **Root MFA** (a second hardware key) and the tax/billing details on the management
   account. → unblocks everything; a suspended payer presents as CI dying with no log.
3. **The Control Tower wizard** — home region, additional governed regions, region deny,
   organisational units, the log-archive key. → unblocks every later account.
   *Home region is chosen once.* And you must govern **`us-east-1` as a second region**,
   whatever your home region is: a certificate attached to a CloudFront distribution can
   only be issued there. Leave it ungoverned and the region-deny policy blocks the
   request, so you cannot put a custom hostname on your CDN at all. No customer data goes
   there — only the certificate.
4. **Create the first Identity Center user** and complete `aws configure sso`.
   → unblocks every profile named in this skill. **From here on, no step runs as root.**
5. **Account Factory** for each workload account. Set its VPC option to *none*.
   → unblocks phase 1.
6. **Permission sets** and their assignments. → unblocks phase 0.1.
7. **Note the expiry date of any startup credits.** Lapsed credits are the most expensive
   credit there is.

Estimated: 2–4 hours, plus Control Tower's own landing-zone build (~60 min unattended).

## Phase 0.1

1. Create the operator permission set (PowerUser + IAM writes; deny IAM users and any
   change to the SSO or landing-zone roles) and **assign it permanently**.
   → unblocks every `terraform apply` in the migration.
   An assignment removed later drops the role ARN out of the state bucket's key policy
   and **the state becomes unreadable**. Delegate the key policy to IAM `:root` so this
   cannot happen at all.

Estimated: 20 minutes.

## Phase 1

1. `terraform -chdir=terraform/<env>/bootstrap init && terraform -chdir=terraform/<env>/bootstrap apply`
   → unblocks every other root. The one place Terraform runs on local state.
2. Move the backend file into place, then
   `terraform -chdir=terraform/<env>/bootstrap init -migrate-state`. → unblocks shared state.
3. `terraform -chdir=terraform/<env>/platform init && terraform -chdir=terraform/<env>/platform apply`
   → unblocks the registry, the OIDC trust and the ECS roles the `env` root reads.
4. **Create the CI environment** in the repository and note its **exact name**.
   → unblocks the publish workflow. The OIDC trust matches the `sub` claim exactly, and
   `Production` is not `production`. Compare
   `terraform -chdir=terraform/prod/platform output -raw oidc_trust_subject` against the
   claim a real job presents.
5. Set the environment's **variables** (the build-time public values, never secrets — they
   end up in the client bundle anyway). → unblocks phase 2's build.

Estimated: 45 minutes.

## Phase 2

1. **Dispatch the publish workflow.** → unblocks the image tag every later apply names.
   `gh workflow run "ECR publish (staging)"` — and the production sibling has
   `workflow_dispatch` as its **only** trigger, on purpose, so this is a human action by
   this page's own definition rather than "nothing". A workflow is only dispatchable once
   it exists on the default branch.
2. **Dispatch it once with a build variable deliberately removed.** → unblocks nothing; it
   is the negative test in `verification-gates.md` — the publish must fail hard rather
   than bake a placeholder URL into an immutable image.
3. Beyond that, nothing while the build is green. If the CI account is billing-suspended,
   that is an operator problem and it presents as a job that dies in 3–5 s with no log.

Estimated: 10 minutes, plus the build (13.5 min on a standard runner).

## Phase 3

1. `terraform -chdir=terraform/<env>/env apply` — **note the two-step form for a fresh
   environment**, see `ordering.md`. → unblocks the database and both one-off task families.
   A `-target` apply writes no root outputs, so `migrate_run_task_command` stays empty
   until the second, untargeted apply.
2. Dispatch the migration workflow. → unblocks the app role, and with it the readiness probe.
3. Approve the point-in-time restore drill, and **delete the drill instance afterwards**
   or it keeps costing. → unblocks phase 4.

Estimated: 40 minutes, plus ~11 min for the drill instance to reach `available`.

## Phase 4

1. Apply with the image tag. → unblocks the service.
2. **Create the DNS validation record** for the certificate, then the service record —
   both by hand if the zone is not yet yours.
   `terraform -chdir=terraform/<env>/env output dns_records_to_create` prints both.
   → unblocks HTTPS on your own hostname.
3. **Set the load balancer idle timeout** by CLI (350 s here, against a 60 s default).
4. **Add your hostname to the existing listener rule** by CLI.
   → Neither of 3 or 4 comes back from a Terraform apply. Re-run them after anything that
   recreates the service.
5. Confirm the rollback: apply the previous tag, watch health, apply forward again.
   → unblocks phase 5; "documented" is not the criterion, **executed** is.

Estimated: 30 minutes, plus certificate validation (minutes to hours, DNS-dependent).

## Phase 6 — the big one

Hand this over as **one block, several days before the cutover** — item 6 alone takes up
to 48 h. Every item is marked **[D-n]** (days before) or **[DAY]** (inside the window).

### [D-n] — days before, in this order

1. **The third-party secrets**, in one file outside the repository, one `NAME=value` per
   line. → unblocks the first `env` apply: ECS resolves every entry in `secrets` before
   the container starts, so a named-but-missing secret is a task that never starts.
   `terraform -chdir=terraform/prod/env output secrets_before_go_live` names both lists
   and what breaks per missing name.
   `AWS_PROFILE=acme-prod-tf node scripts/aws/upload-app-secrets.mjs prod <file>` — then
   delete the file; the uploader never prints a value. Order per name: upload →
   `aws secretsmanager describe-secret --secret-id acme/prod/<NAME>` resolves → *then*
   add the name to `optional_secret_names` and apply. Never the other way round.
2. **The carry-over secrets** — today's values from the old platform's environment, not
   generated. → unblocks a cutover nobody has to apologise for. The generator refuses
   these names for production. A fresh TOTP encryption key locks every admin out; a fresh
   push keypair silently orphans every subscription. Prove the values before uploading:
   `LEGACY_DATABASE_URL=… TOTP_ENCRYPTION_KEY=<candidate> node scripts/aws/verify-totp-key.mjs`,
   `node scripts/aws/verify-vapid-pair.mjs <file> <the public key the old platform serves>`,
   `node scripts/aws/verify-provider-keys.mjs <file>`.
3. **The source database URL**, as a temporary secret you delete afterwards. → unblocks
   the schema diff (week 1, off the critical path) and the dump. It is never echoed,
   never logged, and never passed as a RunTask environment override — that lands it in
   the API call and from there in the audit trail.
4. **The CI environment variables** for the production build, including the exact public
   URL the client bundle is built with — the workflow asserts it. → unblocks the image.
5. **The registrar's zone export.** → unblocks the delegation, and it is the only thing
   that proves no record was missed; the parity check cannot see records you never
   copied. `node scripts/aws/dns-inventory.mjs <domain> --ns <old-ns>` and
   `node scripts/aws/gen-dns-tfvars.mjs > dns.auto.tfvars` turn it into the zone; then
   `node scripts/aws/dns-parity-check.mjs --zone-id "$(terraform -chdir=terraform/prod/platform output -raw dns_zone_id)" --old <old-ns>`
   must read OK for every record before item 6.
6. **The nameserver delegation** at the registrar — the four names in
   `terraform -chdir=terraform/prod/platform output dns_nameservers`; `dns_next_steps`
   prints the order. → unblocks the certificate and the flip. **Up to 48 h each way. Do
   this days before the cutover, never next to it**, and treat it as one-way.
7. **Lower the TTL on the record you will swap, to 60**, at least one *old* TTL before the
   window — resolvers keep the previous value for exactly that long, so lowering it an
   hour before a 3600 s record changes nothing. → unblocks a flip that takes a minute
   **and a rollback that takes a minute**, which is the whole reason stage 2 is
   reversible. In the zone Terraform owns: set `ttl = 60` for that record in
   `dns.auto.tfvars` and apply `terraform/prod/platform`. While the name still lives at
   the old provider, lower it there instead.
8. **Every `terraform apply`.** → unblocks each stage; the production image tags have no
   defaults, deliberately.

### [DAY] — inside the window

9. **The dump** — yours to take, because only you hold the source credentials. Take it
   **through a container on the target engine's major**; a local client one version ahead
   truncated the first attempt silently at 8 of 164 blocks. Take it the night before, and
   let item 11 decide whether it needs retaking.
   `docker run --rm -e PGPASSWORD ... postgres:17 pg_dump --data-only --schema=public --no-owner --no-privileges "$LEGACY" > dump.sql`
   then `aws s3 cp dump.sql s3://<state-bucket>/<dump-prefix>/dump.sql` — that prefix,
   because the dbtools role's S3 read is scoped to it and a database dump does not belong
   behind a CDN even for the minutes it exists.
10. **The go decision on the pre-traffic gate** — it runs while the old platform still
    serves every visitor, so failing it costs nothing. → unblocks the freeze.
11. **The delta query** (read-only, against the source, in `verification-gates.md`).
    → decides whether item 9 has to be redone. All zero collapses the window from ~15
    minutes to ~3.
12. **Freeze the old database — human only, and the most time-critical step of the day.**
    `UPDATE system_settings SET "maintenanceMode" = true;` on the **old** database, then
    **wait 90 seconds before the flip**: the flag is cached ~60 s per running instance, so
    a write that arrives inside that window lands in a database nobody will read again.
    Admin routes are exempt from maintenance mode, so **no admin action may happen on
    either side during it**. → unblocks the restore, and it is what makes stage 1 free to
    abandon. It is also the last moment writes can diverge.
13. **Fire the restore and the four gates** — the agent composes them, only you can run
    them against the prod profile. `dbtools node scripts/aws/restore-dump.mjs s3://…`
    (`--dry-run` first), then coverage → grants → preflight → **cross-tenant probe last**.
    Override only `command`. → unblocks acceptance.
14. **The DNS record swap.** → unblocks everything downstream; TTL 60 (item 7) means about
    a minute. The rollback at this point is pointing the record back.
15. **The go/no-go call on the acceptance checks** — still frozen. → unblocks the release.
16. **Release maintenance mode on the NEW database** (the restore carried the flag across,
    deliberately). → **this is the boundary**: after it, rollback is a redeploy plus
    manual reconciliation with no tooling.
17. **Origin lockdown**, every step of
    `terraform -chdir=terraform/prod/env output origin_lockdown_commands`. Step 7 must
    answer TIMEOUT. → unblocks trusting the CDN's viewer headers, and nothing before it does.
18. If a shared secret's other half lives in another deployment, **set it there in the
    same window**, or its submissions 401.
19. **Switching the old platform off** — a separate decision, taken **at least 24 h after**
    acceptance, never as part of the cutover itself.

Estimated: [D-n] ~2 hours of work spread across at least three days, gated by the
delegation's 48 h · [DAY] ~45 minutes from freeze to release.

---

## Two things to say out loud when handing a block over

**What is reversible and what is not.** The human is the one who will be asked "can we
undo this?" at the worst moment. Put the answer in the block, from the reversibility
table in `ordering.md`.

**What you will do with the result.** "Once 4 and 5 are done I will run the four gates and
report the probe result" tells them whether they can walk away.

---

## What this page does not cover

It assumes the human has the access. If they do not — a registrar login nobody has, an
account owned by a former colleague, a billing suspension — that is a blocker to surface
*now*, in phase 0, not on cutover day. The source migration lost a day to a CI account
whose payment had failed, and the symptom was a job going red in three seconds with no
log at all.
