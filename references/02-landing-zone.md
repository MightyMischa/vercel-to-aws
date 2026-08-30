# 02-landing-zone.md — phases 0 and 0.1

**Effort: 1 day + 0.5 days.** Two phases, because they answer two different questions.
Phase 0 asks *whose account is this and who may act in it*. Phase 0.1 asks *which
identity may create the IAM objects Terraform needs* — and the answer is not the one you
already have.

**Skip this page if the team is already on AWS with an organisation, Identity Center and
an account per environment.** Read `adapting.md` instead; it says which parts you still
owe (the operator permission set, the second governed region, and the KMS delegation) and
which you already have. Do not skip the **irreversibles** section — two of the four
decisions below cannot be undone at any price, and a team already on AWS has usually made
them without noticing.

---

## What phase 0 builds

One organisation, six accounts, and an identity story that never uses the root user
again.

```
Organization (management account, workload-free, the payer)
├── Security   (the landing zone's own foundational OU)
│   ├── Log Archive   aws-logs@<domain>     ← org CloudTrail + config logs, S3, KMS
│   └── Audit         aws-audit@<domain>    ← delegated admin for the security services
├── Workloads                               ← register this OU BEFORE its children
│   ├── Prod          aws-prod@<domain>     ← <project>-prod
│   └── NonProd       aws-staging@<domain>  ← <project>-staging
└── Sandbox           aws-sandbox@<domain>  ← <project>-sandbox
```

Plus: home region chosen once, a region-deny policy on everything else, an organisation
CloudTrail, GuardDuty and Security Hub delegated to Audit, IAM Access Analyzer, root
credential management centralised, budgets, cost anomaly detection, a tag policy, and an
AWS Backup organisation policy pointed at the Workloads OU.

**Cost, measured:** month 0 with six empty accounts is **1–3 $** — GuardDuty and Security
Hub are inside their 30-day trials, so only Config items and KMS bill. After the trials
the landing zone itself costs **20–45 $/month**, and Security Hub is the largest single
line of that. Use the trial as a measurement: the usage page shows the real monthly rate
at day 30, and *then* decide which standards stay. *(Prices 2026-08-26 — verify this is
still true.)*

### Why a second governed region at all

`us-east-1`, and it is not optional. **ACM certificates for CloudFront must live in
`us-east-1`**, whatever your home region is; the certificate ARN is validated against
`^arn:aws:acm:us-east-1:` and a home-region ARN is refused instantly. Control Tower's
built-in region-deny SCP already excepts `acm:*`, `cloudfront:*` and `sts:*` — but it does
**not** except everything you will want there later (the Agent Toolkit endpoint
`aws-mcp.us-east-1.api.aws` was the case here), and a call into a non-governed region
fails as a bare `UnauthorizedOperation` that reads like a permissions bug.

Govern `us-east-1`. Put no customer data in it.

---

## The operator-only steps

These are not "the agent could but shouldn't". They are console-, mailbox- or
identity-bound. Emit them as one block at the start of the phase (see
`operator-blocks.md`), not one at a time across a day.

| # | Step | Why a human |
|---|---|---|
| 1 | Create the six mail aliases on the company domain | **Account emails cannot be changed after account creation.** Mailbox work |
| 2 | Point the management account's root mail at a *distribution list*, not a person; MFA on that mailbox | Account recovery runs through it |
| 3 | Register a **second root MFA device** (a FIDO2 passkey). Root password in the safe, two-person access | AWS explicitly recommends up to 8; mail+phone recovery survives alongside |
| 4 | Tax settings, payment currency, alternate contacts ×3, account alias | Console-only, and root is already there |
| 5 | Read Billing → Credits and write down the **expiry date** | Promotional credits are invisible to `freetier GetAccountPlanState`. The API shows only the signup credits |
| 6 | Run the Control Tower wizard (~60 min) | Wizard |
| 7 | Create your own Identity Center user, the `AWSControlTowerAdmins` and `AWSAccountFactory` groups, MFA | Everything after this waits on it |

Wizard parameters, for the record: home region = your region, additional governed =
`us-east-1`, region deny **enabled**, foundational OU `Security`, additional OU `Sandbox`,
Log Archive and Audit as new accounts on the aliases from step 1, Control-Tower-managed
Identity Center, org trail **on**, KMS encryption **on** with a CMK you created first.

---

## The steps an agent can do

Everything else, and in this order. The pre-flight sweep is read-only and worth running
even when you are sure.

| Step | Command shape | The check |
|---|---|---|
| Pre-flight | `aws configservice describe-configuration-recorders`, `organizations list-aws-service-access-for-organization`, `sso-admin list-instances` | No Config recorder, no Config trusted access, no Identity Center — or if one exists, its region **is** your home region. Control Tower refuses otherwise |
| Quota | `service-quotas get-service-quota --service-code organizations --quota-code L-E619E033` | Default is **5** accounts. Six accounts means requesting an increase. Not blocking for the first five |
| The CMK | `kms create-key` with the key policy verbatim from the Control Tower user guide | One write as root, in the home region, before the wizard |
| SSO profile | `aws configure sso` → profile `<project>` | Then `aws logout` the root session. **From here on, no root.** |
| Harden the management account | password policy, S3 account BPA, EBS default encryption in both governed regions, credential report | See the SCP trap below — this account is not covered by policy |
| Delete default VPCs | in **all** default regions, here 17 | Control Tower clears them only in *governed* regions |
| OUs | `Workloads` created and `controltower enable-baseline`, **then** `Prod` and `NonProd` individually | **Parent before child.** Control Tower runs operations serially only; for landing zone 4.0 the baseline version is **5.0** |
| Accounts | `servicecatalog provision-product` ×3, Account-Factory VPC **off** | The network comes from Terraform and has no NAT gateway |
| Security services | GuardDuty, Security Hub (Central Configuration), Access Analyzer, root credential management — all delegated to **Audit** | The management account may **not** be the Security Hub delegated admin |
| Per member account | S3 BPA, EBS default encryption, alias, password policy, via `AWSControlTowerExecution` | `sts assume-role` onto the exact member role ARN from the management SSO session. No bridge role |
| FinOps | budget + notifications, cost anomaly monitor + subscription | See the sweep |

**Order trap inside the security block.** Centralising root access is three calls and the
order is load-bearing: `organizations enable-aws-service-access iam.amazonaws.com` →
`iam enable-organizations-root-credentials-management` + `enable-organizations-root-sessions`
→ **then** `register-delegated-administrator`. Reversed, the delegation is rejected.

**Region trap inside every block.** `sso-admin` lives in the Identity Center's region;
`organizations` lives in **`us-east-1`**. Set the region per service or half these calls
fail somewhere that looks arbitrary.

---

## Phase 0.1 — the operator permission set

Your day-to-day developer permission set is almost certainly `PowerUserAccess`, and
`PowerUserAccess` **cannot create an OIDC provider or an IAM role** — it allows only
`CreateServiceLinkedRole`. Phase 1's first apply creates both. So phase 0.1 exists solely
to make phase 1 runnable without `AWSAdministratorAccess`.

Build `<Project>TerraformOperator`: PowerUser **plus** IAM writes and KMS key-policy
writes, with an explicit Deny on creating IAM **users** and on touching any SSO or Control
Tower role. Four-hour sessions. Assign it **permanently**, to a real person, and leave the
assignment there.

> **The reason it must be permanent is the sharpest trap in this phase.** Reserved SSO
> role ARNs are not stable — when the last assignment of a permission set is removed, its
> ARN disappears. A KMS key policy that *names* that ARN then references nothing, and the
> Terraform state bucket becomes unreadable. **Delegate the state key's policy to IAM
> instead**, with a single statement granting `kms:*` to `arn:aws:iam::<account>:root`, and
> let IAM policies do the actual gating. Break-glass is then
> `AWSControlTowerExecution`, assumable from the management account, which the IAM
> delegation already covers — no dedicated recovery role needed.

**Acceptance criterion, as a command:** a `terraform apply` that creates an IAM role
completes **without** `AWSAdministratorAccess`.

---

## The verification sweep

Run it after each phase and once at the end, across all six accounts via their SSO
profiles. Absence of a finding is only evidence if you asked the right question, so these
are the questions:

| What | Expected |
|---|---|
| `sts get-caller-identity --profile <project>` | an **`AssumedRole` / `AWSReservedSSO_…`**, never `:root`. This one line is the phase's headline |
| Organizations | 6 accounts, OUs `Security` / `Workloads{Prod,NonProd}` / `Sandbox`, region-deny SCP attached, tag policy attached |
| Control Tower | landing zone `ACTIVE`, every account **`Enrolled`**, **0 drift** |
| CloudTrail | exactly 1 org trail, multi-region, log-file validation on, KMS-encrypted, bucket in Log Archive |
| GuardDuty | a detector **in both governed regions in every account**, admin = Audit — **and the protection plans explicitly** (S3, RDS, Fargate runtime). `--auto-enable-organization-members ALL` does **not** turn optional plans on |
| Security Hub | Central Configuration active, 6 members, standards attached. `PENDING` on the management account for **up to 24 h** is documented behaviour, not a fault |
| IAM | credential report with **no root access keys**, password policy, alias, 3 alternate contacts per account, both custom permission sets present |
| Accounts | S3 BPA and EBS default encryption `true` everywhere; management account has **no default VPCs**; backup policy attached to Workloads |
| Budgets | ≥ 1 budget with **4 notifications** — ACTUAL at 50/80/100 % and FORECASTED at 100 % — plus an anomaly monitor **and** its subscription |
| Baseline | the AWS Startup Security Baseline **ACCT.01–16** as a table in the closing report |

Two of those rows exist because a partial state looks identical to a finished one: a
GuardDuty detector with no protection plans reports "enabled", and a budget with no
notification reports "created".

---

## The irreversibles

Write these into the migration ledger before you start.

| Decision | Reversible? | Consequence |
|---|---|---|
| **Account email addresses** | **No** | Cannot be changed after account creation. This is why the aliases are operator step 1 |
| **Home region** | **No** | Chosen once, in the wizard |
| Identity Center's region | No | Must equal the home region; a pre-existing instance elsewhere blocks Control Tower |
| Everything else in phase 0 | Yes, expensively | Decommissioning a landing zone is a day of work, not a `destroy` |

---

## Traps

Full symptom-first list in `gotchas.md` §A. The four that are specific to this phase and
change what you *build* rather than how you debug it:

**1 · SCPs do not apply to the management account.** Not the region deny, not the tag
policy, nothing. That is the whole argument for keeping it workload-free — it is the one
account where a mistake has no guardrail — and it is why its default VPCs, S3 BPA and EBS
encryption are done explicitly rather than assumed from the organisation policy.

**2 · Control Tower clears default VPCs only in governed regions.** The 15 ungoverned ones
keep theirs in every member account. They are unreachable behind the region deny, which
makes it an accepted residual risk rather than a gap — but only in member accounts. In the
management account (see trap 1) delete all 17 by hand.

**3 · The tag policy blocks nothing.** Without an `enforced_for` block it only *reports*
non-compliance. A "negative test" against it proves nothing. The real enforcement is the
Terraform provider's `default_tags` plus variable validation — which is phase 1's job, not
this one's. Do not let a green tag policy stand in for it.

**4 · Account Factory is invisible to an admin.** Provisioning needs
`AWSServiceCatalogEndUserAccess`; the administrator role does not see the artifact and the
error says "not found". Use a dedicated end-user profile, and resolve product ids fresh via
`search-products` / `describe-product` on **every** run — the ids change after every
Account Factory edit.

---

## What this phase does not establish

- **Nothing runs.** Six accounts, zero VPCs, zero clusters. The first thing that trips
  over this is ECS Express Mode, whose default path wants default subnets and finds none —
  which is what *forces* the network phase ahead of the rollout phase.
- **No Terraform state exists yet.** The state bucket is phase 1's first act.
- **The tag policy does not enforce tags** (trap 3). Until phase 1's `default_tags`, an
  untagged resource is possible and nothing stops it.
- **Security Hub findings are not yet meaningful.** The management account can sit
  `PENDING` for 24 h, and the trials mean the first 30 days of cost data are not the real
  rate.
- **Credits are not proven to be on the payer.** The Free Tier API cannot see promotional
  credits; only the Billing console can. If they landed on a different account they are not
  shared organisation-wide, and you will find out at the first invoice.
