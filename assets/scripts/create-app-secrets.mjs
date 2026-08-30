#!/usr/bin/env node
/**
 * Creates the ACME application secrets for one environment in AWS Secrets
 * Manager — the ones that are pure randomness and therefore have no source
 * outside this script.
 *
 * The values are generated here and written straight to Secrets Manager. They
 * are never printed, never written to a file, and never passed on a command
 * line (the AWS CLI reads each one from a temporary file that is removed
 * immediately, so it cannot be read out of `ps` either). The only output is
 * secret names and whether each one was created, skipped or rotated.
 *
 * Third-party credentials (Anthropic, Stripe, Resend, VAPID, Turnstile,
 * Sentry, Inngest) are NOT handled here: they have an issuer, so they are
 * uploaded from wherever they already exist — see
 * scripts/aws/upload-app-secrets.mjs.
 *
 * Usage:
 *   AWS_PROFILE=acme-staging-tf node scripts/aws/create-app-secrets.mjs staging
 *   … --rotate NAME          replace an existing value (new version, old kept)
 *   … --dry-run              list what would happen, touch nothing
 *   … --allow-fresh NAME     create a carry-over secret from fresh randomness
 *
 * For `prod` the six carry-over secrets are REFUSED rather than generated (exit
 * 1), because production inherits a restored database and a live marketing
 * site: see the `carryOver` note on SECRETS below.
 *
 * Existing secrets are left alone unless --rotate names them: re-running is
 * safe and idempotent.
 */

import { execFileSync } from 'node:child_process'
import { randomBytes, randomUUID } from 'node:crypto'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const REGION = process.env.AWS_REGION ?? 'eu-central-1'

const args = process.argv.slice(2)
const environment = args.find((a) => !a.startsWith('--')) ?? 'staging'
const dryRun = args.includes('--dry-run')
const rotate = new Set(
  args.flatMap((a, i) => (a === '--rotate' && args[i + 1] ? [args[i + 1]] : [])),
)
/**
 * Opt out of the carry-over guard for one named secret. Deliberately per-name:
 * a blanket `--force` would let one green-field decision wave through the key
 * that orphans every enrolled authenticator.
 */
const allowFresh = new Set(
  args.flatMap((a, i) => (a === '--allow-fresh' && args[i + 1] ? [args[i + 1]] : [])),
)

if (!['staging', 'prod'].includes(environment)) {
  console.error(`environment must be staging or prod, got "${environment}"`)
  process.exit(2)
}

/** 32 bytes of entropy as hex — the shape every validator in the app expects. */
const hex32 = () => randomBytes(32).toString('hex')

/**
 * Each entry is a secret this application refuses to boot without, or one that
 * signs something. `why` ends up in the secret's description, so an operator
 * reading the console knows what breaks if it is rotated.
 */
/**
 * `carryOver` marks a secret that is NOT free randomness for an environment
 * that inherits an existing database or an existing peer system. A fresh value
 * is only correct for a green-field environment.
 *
 * This is the phase-6 trap: for prod-on-AWS these are *created*, not rotated,
 * but the data they authenticate against is restored from today's production —
 * so a fresh value has exactly the effect of a rotation with no backfill.
 * `TOTP_ENCRYPTION_KEY` is the sharp one: `User.totpSecret` and
 * `AdminUser.totpSecret` hold AES-256-GCM ciphertext, admin 2FA is mandatory,
 * and the documented break-glass is a per-admin `UPDATE`.
 */
const SECRETS = [
  { name: 'JWT_SECRET', value: hex32, carryOver: true, why: 'Signs user session tokens. Rotating logs everyone out.' },
  { name: 'ADMIN_JWT_SECRET', value: hex32, carryOver: true, why: 'Signs admin session tokens. Separate from JWT_SECRET on purpose.' },
  { name: 'TOTP_TEMP_SECRET', value: hex32, why: 'Signs the short-lived 2FA verification token (Wave 3-A).' },
  { name: 'ADMIN_TOTP_TEMP_SECRET', value: hex32, why: 'Signs admin 2FA verification and mandatory-2FA setup bridge tokens.' },
  { name: 'TRUSTED_DEVICE_SECRET', value: hex32, carryOver: true, why: 'Signs the 30-day trusted-device cookie.' },
  { name: 'IMPERSONATION_SECRET', value: hex32, why: 'Signs admin impersonation session tokens (Wave 3-D).' },
  { name: 'TOTP_ENCRYPTION_KEY', value: hex32, carryOver: true, why: 'Encrypts stored TOTP secrets at rest. Rotating orphans every enrolled authenticator.' },
  { name: 'CALENDAR_TOKEN_KEY', value: hex32, carryOver: true, why: 'Encrypts personal iCal feed tokens (Wave 3-G). Rotating invalidates subscribed calendars.' },
  { name: 'INTERNAL_API_SECRET', value: hex32, why: "Authenticates the middleware's own maintenance-mode probe." },
  { name: 'CRON_SECRET', value: hex32, why: 'Authenticates scheduled job invocations against /api/cron/*.' },
  { name: 'TELEMETRY_HMAC_SECRET', value: hex32, why: 'Signs usage-telemetry payloads. The pseudonym already rotates at the UTC month boundary, so a fresh key only moves that boundary.' },
  { name: 'MARKETING_INBOUND_SECRET', value: hex32, carryOver: true, why: 'Authenticates lead submissions forwarded from the marketing site. example.com holds the other half.' },
  {
    name: 'DATABASE_APP_PASSWORD',
    // No punctuation: this one ends up inside a connection URL, and a URL that
    // needs percent-encoding to be correct is a URL that will be wrong once.
    value: () => randomBytes(24).toString('base64url'),
    why: 'Password of the acme_app database role. scripts/aws/bootstrap-app-role.mjs applies it to the database.',
  },
]

function aws(cliArgs, secretValue) {
  if (secretValue === undefined) {
    return execFileSync('aws', cliArgs, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
  }
  // The value goes through a file, not through argv: command lines are visible
  // to every process on the machine. It is stored as a SecretString, not a
  // SecretBinary - ECS `valueFrom` injection can only read the former.
  const dir = mkdtempSync(join(tmpdir(), 'kz-secret-'))
  const file = join(dir, 'value')
  try {
    writeFileSync(file, secretValue, { mode: 0o600 })
    return execFileSync('aws', [...cliArgs, `file://${file}`], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    })
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

function exists(name) {
  try {
    aws(['secretsmanager', 'describe-secret', '--region', REGION, '--secret-id', name])
    return true
  } catch (err) {
    if (/ResourceNotFoundException/.test(String(err.stderr ?? err))) return false
    throw err
  }
}

let created = 0
let rotated = 0
let skipped = 0
let refused = 0

for (const secret of SECRETS) {
  const name = `acme/${environment}/${secret.name}`
  const present = dryRun ? exists(name) : exists(name)

  if (present && !rotate.has(secret.name)) {
    console.log(`skip     ${name} (exists; --rotate ${secret.name} to replace)`)
    skipped++
    continue
  }

  // The carry-over guard. Only prod inherits a restored database and a live
  // peer system, so only prod is gated; staging stays green-field.
  if (environment === 'prod' && secret.carryOver && !allowFresh.has(secret.name)) {
    console.error(`REFUSED  ${name}`)
    console.error(`         ${secret.why}`)
    console.error(
      '         Production inherits this from the database being restored or from a peer system.',
    )
    console.error(
      `         Upload today's value with upload-app-secrets.mjs, or pass --allow-fresh ${secret.name}`,
    )
    console.error('         if a fresh value really is intended.')
    refused++
    continue
  }

  if (dryRun) {
    console.log(`${present ? 'would rotate' : 'would create'}  ${name}`)
    continue
  }

  const value = secret.value()
  if (present) {
    aws(
      ['secretsmanager', 'put-secret-value', '--region', REGION, '--secret-id', name, '--client-request-token', randomUUID(), '--secret-string'],
      value,
    )
    console.log(`rotated  ${name}`)
    rotated++
  } else {
    aws(
      [
        'secretsmanager', 'create-secret', '--region', REGION, '--name', name,
        '--description', `ACME ${environment}: ${secret.why}`,
        '--tags', `Key=Environment,Value=${environment}`, 'Key=Project,Value=acme', 'Key=Owner,Value=platform-team',
        '--secret-string',
      ],
      value,
    )
    console.log(`created  ${name}`)
    created++
  }
}

console.log(
  `\n${created} created, ${rotated} rotated, ${skipped} left alone, ${refused} refused.`,
)
if (created > 0 || rotated > 0) {
  console.log(
    'The values were never printed. Read one back with:\n' +
      `  aws secretsmanager get-secret-value --region ${REGION} --secret-id acme/${environment}/<NAME>`,
  )
}
// A refusal is the whole point of the guard, so it must not exit 0: the caller
// is mid-runbook and a green exit reads as "the environment is complete".
if (refused > 0) process.exit(1)
