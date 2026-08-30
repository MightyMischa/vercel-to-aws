#!/usr/bin/env node
/**
 * Uploads third-party credentials into AWS Secrets Manager from a local file,
 * without any of them being displayed, logged or committed.
 *
 * These are the secrets that have an issuer — Anthropic, Stripe, Resend, the
 * VAPID pair, Turnstile, Sentry, Inngest — so unlike the ones in
 * scripts/aws/create-app-secrets.mjs they cannot be generated; they have to
 * come from wherever they already exist.
 *
 * The contract this script keeps:
 *   - it reads the file, and prints only KEY NAMES and outcomes, never values;
 *   - values reach the AWS CLI through a temporary file, never through argv,
 *     so they are not visible in the process list;
 *   - it refuses to run on a file inside the repository, so an accidental
 *     `git add` cannot happen in the first place.
 *
 * Usage:
 *   AWS_PROFILE=acme-staging-tf \
 *     node scripts/aws/upload-app-secrets.mjs staging C:\tmp\staging-secrets.env
 *   … --overwrite     replace values that already exist (default: leave alone)
 *   … --dry-run       list what would happen, touch nothing
 *
 * File format — one `NAME=value` per line, `#` comments and blank lines
 * ignored, value taken verbatim after the first `=` (so `=` inside a value is
 * fine); surrounding single or double quotes are stripped.
 *
 * DELETE THE FILE AFTERWARDS. The script says so again when it finishes.
 */

import { execFileSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'

const REGION = process.env.AWS_REGION ?? 'eu-central-1'

const args = process.argv.slice(2)
const positional = args.filter((a) => !a.startsWith('--'))
const environment = positional[0] ?? 'staging'
const filePath = positional[1]
const overwrite = args.includes('--overwrite')
const dryRun = args.includes('--dry-run')

if (!['staging', 'prod'].includes(environment) || !filePath) {
  console.error('usage: node scripts/aws/upload-app-secrets.mjs <staging|prod> <file> [--overwrite] [--dry-run]')
  process.exit(2)
}

const absolute = resolve(filePath)
if (absolute.startsWith(resolve(process.cwd()))) {
  console.error(
    `refusing to read ${absolute}: it is inside the repository.\n` +
      'Keep the file somewhere else (C:\\tmp\\… or /tmp/…) so it can never be committed.',
  )
  process.exit(2)
}

/**
 * Every name this script accepts. An unknown name is a typo far more often
 * than a new secret, and a typo would create a secret nothing ever reads.
 * Add new names here deliberately.
 */
const KNOWN = new Set([
  // --- issued by a third party: no value exists until someone fetches it -----
  'ANTHROPIC_API_KEY',
  'RESEND_API_KEY',
  'RESEND_WEBHOOK_SECRET',
  'STRIPE_SECRET_KEY',
  'STRIPE_WEBHOOK_SECRET',
  'VAPID_PRIVATE_KEY',
  'VAPID_SUBJECT',
  'TURNSTILE_SECRET_KEY',
  'SENTRY_DSN',
  'SENTRY_AUTH_TOKEN',
  'INNGEST_EVENT_KEY',
  'INNGEST_SIGNING_KEY',
  'LINEAR_API_KEY',
  'UPSTASH_REDIS_REST_URL',
  'UPSTASH_REDIS_REST_TOKEN',
  'E2E_RATE_LIMIT_BYPASS_SECRET',

  // --- carry-over: generated originally, but a PRIOR value now has to win ----
  //
  // These belong to create-app-secrets.mjs' family - pure randomness, no issuer
  // - and this script used to reject them for exactly that reason. That split
  // held until an environment had to INHERIT one.
  //
  // The case is real and it is this one: an existing production value decrypts
  // data the restore is about to carry over, or authenticates a peer system, so
  // the new environment must be given that value rather than a fresh one.
  // create-app-secrets.mjs cannot do it - it generates, it does not accept. So
  // the only path is here, and rejecting them left no path at all.
  //
  // TOTP_ENCRYPTION_KEY is the sharp one: it decrypts User.totpSecret, and a
  // fresh value orphans every enrolled authenticator with admin 2FA mandatory.
  'TOTP_ENCRYPTION_KEY',
  'CALENDAR_TOKEN_KEY',
  'TRUSTED_DEVICE_SECRET',
  'JWT_SECRET',
  'ADMIN_JWT_SECRET',
  'MARKETING_INBOUND_SECRET',
])

function parse(text) {
  const entries = []
  const problems = []
  text.split(/\r?\n/).forEach((raw, i) => {
    const line = raw.trim()
    if (!line || line.startsWith('#')) return
    const eq = line.indexOf('=')
    if (eq < 1) {
      problems.push(`line ${i + 1}: not NAME=value`)
      return
    }
    const name = line.slice(0, eq).trim().replace(/^export\s+/, '')
    let value = line.slice(eq + 1).trim()
    if ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'"))) {
      value = value.slice(1, -1)
    }
    if (!value) {
      problems.push(`${name}: empty value`)
      return
    }
    if (!KNOWN.has(name)) {
      problems.push(`${name}: not a known secret name — fix the spelling or add it to KNOWN`)
      return
    }
    entries.push({ name, value })
  })
  return { entries, problems }
}

function aws(cliArgs, secretValue) {
  if (secretValue === undefined) {
    return execFileSync('aws', cliArgs, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
  }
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

const { entries, problems } = parse(readFileSync(absolute, 'utf8'))

for (const p of problems) console.error(`skip  ${p}`)
if (entries.length === 0) {
  console.error('nothing to upload.')
  process.exit(problems.length ? 1 : 0)
}

let created = 0
let updated = 0
let left = 0

for (const { name, value } of entries) {
  const id = `acme/${environment}/${name}`
  const present = exists(id)

  if (present && !overwrite) {
    console.log(`leave    ${id} (exists; --overwrite to replace)`)
    left++
    continue
  }
  if (dryRun) {
    console.log(`${present ? 'would update' : 'would create'}  ${id}`)
    continue
  }

  if (present) {
    aws(
      ['secretsmanager', 'put-secret-value', '--region', REGION, '--secret-id', id, '--client-request-token', randomUUID(), '--secret-string'],
      value,
    )
    console.log(`updated  ${id}`)
    updated++
  } else {
    aws(
      [
        'secretsmanager', 'create-secret', '--region', REGION, '--name', id,
        '--description', `ACME ${environment}: third-party credential ${name}`,
        '--tags', `Key=Environment,Value=${environment}`, 'Key=Project,Value=acme', 'Key=Owner,Value=platform-team',
        '--secret-string',
      ],
      value,
    )
    console.log(`created  ${id}`)
    created++
  }
}

console.log(`\n${created} created, ${updated} updated, ${left} left alone.`)
console.log(`Now delete ${absolute} — it still holds every value in plain text.`)
