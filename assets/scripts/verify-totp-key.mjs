#!/usr/bin/env node
/**
 * Is this TOTP_ENCRYPTION_KEY the one production's data was encrypted with?
 *
 * Why this script exists
 * ---------------------
 * Vercel marks these values "sensitive": write-only, hidden from the CLI and
 * from the dashboard. So the production value cannot be read back, only
 * guessed at from a local copy -- and a wrong guess is invisible. It produces a
 * perfectly healthy environment in which every enrolled authenticator is
 * silently undecryptable, admin 2FA is mandatory, and the only way back is a
 * per-admin UPDATE.
 *
 * AES-256-GCM makes the guess checkable. The auth tag fails closed: a wrong key
 * throws rather than returning plausible bytes, so there are no false
 * positives.
 *
 * Safety, because this runs against the LIVE database
 * --------------------------------------------------
 * Three independent things stop this from writing, not one:
 *
 *   1. the session is opened with `default_transaction_read_only=on`, so the
 *      SERVER refuses any write -- a bug in this file cannot get past it;
 *   2. that setting is read back and the run aborts if it did not take, because
 *      a connection parameter the pooler silently drops would leave only good
 *      intentions;
 *   3. the only statement issued is a SELECT of one column with a LIMIT.
 *
 * The connection string is passed through the environment, never argv, so it
 * does not appear in the process list. No key, no ciphertext and no plaintext
 * is ever printed.
 *
 * Usage:
 *   LEGACY_DATABASE_URL=postgresql://...  \
 *   TOTP_ENCRYPTION_KEY=<candidate>       \
 *   node scripts/aws/verify-totp-key.mjs [--samples 5]
 *
 * Requires `psql` on PATH. `pg` is deliberately not a dependency of this
 * repository -- it uses Prisma, and adding a driver to run one SELECT would be
 * the wrong trade.
 *
 * Exit codes:
 *   0  the candidate decrypts production's data - it IS the key
 *   1  it does not - do not use it
 *   2  could not decide (no enrolled rows, bad input, connection failure)
 */

import { scryptSync, createDecipheriv } from 'node:crypto'
import { execFileSync } from 'node:child_process'

const url = process.env.LEGACY_DATABASE_URL
const key = process.env.TOTP_ENCRYPTION_KEY
if (!url) {
  console.error('LEGACY_DATABASE_URL is required (read-only use).')
  process.exit(2)
}
if (!key) {
  console.error('TOTP_ENCRYPTION_KEY is required (the candidate to test).')
  process.exit(2)
}
if (key.length < 32) {
  console.error('TOTP_ENCRYPTION_KEY must be at least 32 characters; the app would refuse this one too.')
  process.exit(2)
}

const flag = process.argv.indexOf('--samples')
const samples = flag > -1 && process.argv[flag + 1]
  ? Math.min(50, Math.max(1, parseInt(process.argv[flag + 1], 10) || 5))
  : 5

/**
 * Split the URL into discrete PG* variables.
 *
 * Not a URI in argv (world-readable) and not a URI in PGDATABASE either: psql
 * does not expand a URI there, so it tries to open a database literally named
 * "postgresql://..." and then sits waiting for a password prompt that nobody
 * will ever answer. Discrete variables are unambiguous and stay out of argv.
 *
 * `?schema=` is Prisma-only and libpq rejects it, so it is dropped rather than
 * translated.
 */
function pgEnvFrom(raw) {
  let u
  try {
    u = new URL(raw)
  } catch {
    console.error('LEGACY_DATABASE_URL is not a valid URL.')
    process.exit(2)
  }
  const readOnly = '-c default_transaction_read_only=on'
  const existing = u.searchParams.get('options')
  return {
    PGHOST: u.hostname,
    PGPORT: u.port || '5432',
    PGUSER: decodeURIComponent(u.username),
    PGPASSWORD: decodeURIComponent(u.password),
    PGDATABASE: u.pathname.replace(/^\//, '') || 'postgres',
    PGSSLMODE: u.searchParams.get('sslmode') ?? 'prefer',
    PGOPTIONS: existing ? `${existing} ${readOnly}` : readOnly,
    PGCONNECT_TIMEOUT: '15',
  }
}

const pgEnv = pgEnvFrom(url)

function query(sql) {
  return execFileSync('psql', ['-At', '-w', '-v', 'ON_ERROR_STOP=1', '-c', sql], {
    encoding: 'utf8',
    // -w plus stdio ignore: never prompt. A missing credential must fail fast,
    // not hang forever waiting on a terminal that is not there.
    stdio: ['ignore', 'pipe', 'pipe'],
    timeout: 30000,
    env: { ...process.env, ...pgEnv },
  })
}

function run(sql) {
  try {
    return query(sql)
  } catch (e) {
    const reason = String(e.stderr ?? e.message).trim().split('\n')[0]
    console.error('query failed:', reason)
    process.exit(2)
  }
}

// --- guard 2: prove the read-only session actually took ---------------------
const roSetting = run('SHOW default_transaction_read_only').trim()
if (roSetting !== 'on') {
  console.error(`refusing to continue: the session is not read-only (got "${roSetting}").`)
  console.error('The connection parameter was dropped, most likely by a pooler. Do not run this')
  console.error('against production without it.')
  process.exit(2)
}
console.log('session is read-only (server-enforced)')

// A first contact that reads nothing: proves the connection, the URL handling
// and the read-only pin, and stops before touching a single row. Worth having
// as a separate step the first time this is pointed at production.
if (process.argv.includes('--check-only')) {
  const where = run('SELECT current_database() || \' @ \' || inet_server_addr()').trim()
  console.log(`connected to ${where}`)
  console.log('--check-only: stopping before reading any data.')
  process.exit(0)
}

// --- read the ciphertext ----------------------------------------------------
const rows = []
for (const table of ['User', 'AdminUser']) {
  const out = run(`SELECT "totpSecret" FROM "${table}" WHERE "totpSecret" IS NOT NULL LIMIT ${samples}`)
  for (const line of out.split(/\r?\n/)) {
    const v = line.trim()
    if (v) rows.push({ table, value: v })
  }
}

if (rows.length === 0) {
  console.log('No enrolled TOTP rows in production.')
  console.log('Nothing is encrypted with this key today, so any value is safe - but set it')
  console.log('deliberately and keep it, because the FIRST enrolment binds it.')
  process.exit(2)
}

// --- decide -----------------------------------------------------------------
// Must match src/lib/totp.ts exactly: scrypt with a fixed salt, then
// AES-256-GCM over `iv:authTag:ciphertext`, all hex.
const derive = (k) => scryptSync(k, 'acme-totp-salt', 32)

function tryDecrypt(stored, k) {
  const [ivHex, tagHex, dataHex] = String(stored).split(':')
  if (!ivHex || !tagHex || !dataHex) return { ok: false, reason: 'not in iv:tag:data form' }
  try {
    const d = createDecipheriv('aes-256-gcm', derive(k), Buffer.from(ivHex, 'hex'))
    d.setAuthTag(Buffer.from(tagHex, 'hex'))
    const out = d.update(dataHex, 'hex', 'utf8') + d.final('utf8')
    // A TOTP secret is base32. Shape-check so a freak tag pass cannot read as success.
    return /^[A-Z2-7]{16,}$/.test(out)
      ? { ok: true }
      : { ok: false, reason: 'decrypted, but not a base32 secret' }
  } catch {
    return { ok: false, reason: 'auth tag rejected the key' }
  }
}

let good = 0
const reasons = new Set()
for (const row of rows) {
  const r = tryDecrypt(row.value, key)
  if (r.ok) good++
  else reasons.add(r.reason)
}

const byTable = rows.reduce((acc, r) => ((acc[r.table] = (acc[r.table] ?? 0) + 1), acc), {})
console.log(`tested ${rows.length} ciphertext(s): ${Object.entries(byTable).map(([t, n]) => `${t}=${n}`).join(', ')}`)
console.log(`decrypted cleanly: ${good}/${rows.length}`)

if (good === rows.length) {
  console.log('\nMATCH - this candidate IS production\'s TOTP_ENCRYPTION_KEY.')
  console.log('Upload it instead of the rotated value, and the 2FA re-enrolment is unnecessary.')
  process.exit(0)
}
if (good > 0) {
  console.log('\nPARTIAL - some rows decrypt and some do not, so more than one key has been in')
  console.log('use. Do not migrate until that is understood; a single value orphans the rest.')
  process.exit(1)
}
console.log(`\nNO MATCH (${[...reasons].join('; ')}).`)
console.log('Keep the rotated value and announce the 2FA re-enrolment.')
process.exit(1)
