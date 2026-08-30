#!/usr/bin/env node
/**
 * Are the third-party keys in the local .env actually valid?
 *
 * Vercel will not hand its production values back (they are "sensitive":
 * write-only, hidden from CLI and dashboard), so the local .env is the only
 * candidate source. A third-party key is different from an encryption key
 * though: it does not have to be "the production one", it only has to WORK.
 * The issuer is the authority on that, so this asks it.
 *
 * Every call is read-only -- a list endpoint, nothing created, nothing sent.
 * Keys are never printed; only their name and the verdict.
 *
 * Usage:
 *   node scripts/aws/verify-provider-keys.mjs [path-to-.env]
 */

import { readFileSync } from 'node:fs'

const file = process.argv[2] ?? '.env'

function readEnv(path) {
  const out = {}
  for (const line of readFileSync(path, 'utf8').split(/\r?\n/)) {
    if (/^\s*#/.test(line)) continue
    const i = line.indexOf('=')
    if (i < 0) continue
    const k = line.slice(0, i).trim()
    let v = line.slice(i + 1).trim()
    if (v.length >= 2 && ((v[0] === '"' && v.at(-1) === '"') || (v[0] === "'" && v.at(-1) === "'"))) {
      v = v.slice(1, -1)
    }
    if (k && v) out[k] = v
  }
  return out
}

// A 401/403 is a real answer: the key is wrong. Anything else (network, 5xx)
// is "could not decide" and must not be reported as a pass.
const checks = [
  {
    name: 'ANTHROPIC_API_KEY',
    run: async (key) => {
      const r = await fetch('https://api.anthropic.com/v1/models?limit=1', {
        headers: { 'x-api-key': key, 'anthropic-version': '2023-06-01' },
      })
      if (r.ok) return { ok: true, detail: 'models endpoint accepted the key' }
      if (r.status === 401 || r.status === 403) return { ok: false, detail: `rejected (${r.status})` }
      return { ok: null, detail: `undecided (HTTP ${r.status})` }
    },
  },
  {
    name: 'RESEND_API_KEY',
    run: async (key) => {
      const auth = { Authorization: `Bearer ${key}` }

      // `GET /domains` needs FULL access. A key correctly scoped to "Sending
      // access" - which is what production should have - answers 401 with
      // name: "restricted_api_key". Reading that as a bad key is wrong, and it
      // is wrong in the expensive direction: it sends someone hunting for a
      // fault in the one key that was configured properly.
      const dom = await fetch('https://api.resend.com/domains', { headers: auth })
      if (dom.ok) {
        const body = await dom.json().catch(() => null)
        const names = body?.data?.map((d) => d.name).filter(Boolean) ?? []
        // A full-access key can say which domains it may send from, and that is
        // worth more than a pass: a key scoped to someone else's sandbox
        // authenticates perfectly and silently drops every real address.
        return {
          ok: true,
          detail: names.length ? `full access; verified domains: ${names.join(', ')}` : 'full access, but no domains on this account',
        }
      }

      const why = await dom.json().catch(() => null)
      if (why?.name !== 'restricted_api_key' && (dom.status === 401 || dom.status === 403)) {
        return { ok: false, detail: `rejected (${dom.status})` }
      }

      // Sending-scoped: ask the one endpoint it IS allowed to use, with a body
      // that cannot send anything. 401 means the key is bad; 422 means the key
      // was accepted and only the payload was refused.
      const send = await fetch('https://api.resend.com/emails', {
        method: 'POST',
        headers: { ...auth, 'Content-Type': 'application/json' },
        body: JSON.stringify({}),
      })
      if (send.status === 422 || send.status === 400) {
        return { ok: true, detail: 'valid, sending-scoped (cannot list domains - check them in the dashboard)' }
      }
      if (send.status === 401 || send.status === 403) return { ok: false, detail: `rejected (${send.status})` }
      return { ok: null, detail: `undecided (HTTP ${send.status})` }
    },
  },
  {
    name: 'STRIPE_SECRET_KEY',
    run: async (key) => {
      const r = await fetch('https://api.stripe.com/v1/customers?limit=1', {
        headers: { Authorization: `Bearer ${key}` },
      })
      const live = key.startsWith('sk_live_') || key.startsWith('rk_live_')
      if (r.ok) return { ok: true, detail: live ? 'valid, LIVE mode' : 'valid, TEST mode - not production' }
      if (r.status === 401 || r.status === 403) return { ok: false, detail: `rejected (${r.status})` }
      return { ok: null, detail: `undecided (HTTP ${r.status})` }
    },
  },
  {
    name: 'TURNSTILE_SECRET_KEY',
    run: async (key) => {
      // siteverify with a deliberately invalid token: a wrong SECRET answers
      // invalid-input-secret, a right one answers invalid-input-response.
      const body = new URLSearchParams({ secret: key, response: 'not-a-real-token' })
      const r = await fetch('https://challenges.cloudflare.com/turnstile/v0/siteverify', {
        method: 'POST', body,
      })
      if (!r.ok) return { ok: null, detail: `undecided (HTTP ${r.status})` }
      const j = await r.json().catch(() => null)
      const codes = j?.['error-codes'] ?? []
      if (codes.includes('invalid-input-secret')) return { ok: false, detail: 'Cloudflare rejects this secret' }
      if (codes.includes('invalid-input-response') || j?.success === false) {
        return { ok: true, detail: 'secret accepted (the dummy token was rejected, as intended)' }
      }
      return { ok: null, detail: `undecided (${JSON.stringify(codes)})` }
    },
  },
]

const env = readEnv(file)
console.log(`checking ${file}\n`)

let bad = 0
let undecided = 0
for (const c of checks) {
  const key = env[c.name]
  if (!key) { console.log(`  --      ${c.name.padEnd(24)} not in this file`); continue }
  let verdict
  try { verdict = await c.run(key) } catch (e) { verdict = { ok: null, detail: `undecided (${e.message})` } }
  const mark = verdict.ok === true ? '  OK   ' : verdict.ok === false ? '  FAIL ' : '  ?    '
  console.log(`${mark} ${c.name.padEnd(24)} ${verdict.detail}`)
  if (verdict.ok === false) bad++
  if (verdict.ok === null) undecided++
}

console.log('')
if (bad) { console.log(`${bad} key(s) rejected by the issuer - do not upload those.`); process.exit(1) }
if (undecided) { console.log(`${undecided} undecided - re-run; do not treat as a pass.`); process.exit(2) }
console.log('All present keys were accepted by their issuer.')
