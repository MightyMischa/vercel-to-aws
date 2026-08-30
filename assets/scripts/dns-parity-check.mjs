#!/usr/bin/env node
/**
 * Proves a Route 53 hosted zone answers identically to the nameservers that are
 * still authoritative, BEFORE the NS delegation is switched at the registrar.
 *
 * Why this exists
 * ---------------
 * Moving example.com to Route 53 is the step in phase 6 with the longest lead
 * time and the worst failure mode. The NS change propagates for up to 48 hours,
 * and the records that break are never the ones being worked on: it is the MX
 * that stops inbound mail, or `resend._domainkey` that makes every transactional
 * mail start failing DKIM two days later, quietly, with no error anywhere in the
 * application.
 *
 * So the flip is gated on a comparison rather than on care. This script asks
 * BOTH sets of nameservers, directly and authoritatively, for every record the
 * new zone contains, and refuses to pass on any difference.
 *
 * What it proves, and the half it CANNOT prove
 * --------------------------------------------
 * It enumerates the record set out of Route 53, so it proves: "everything we
 * put in the new zone answers exactly what the old one answers". It cannot
 * prove the other direction - a record that exists at All-Inkl and was never
 * copied is invisible here, because there is no way to enumerate a zone you do
 * not control (AXFR is refused, and it should be).
 *
 * That half is covered by the All-Inkl zone export, and only by it. Both halves
 * are required. A green run of this script against an incomplete zone is a
 * green run against an incomplete zone.
 *
 * Usage:
 *   node scripts/aws/dns-parity-check.mjs --zone-id Z0123456789ABCDEFGHIJ \
 *     --old ns1.registrar.example
 *
 * Options:
 *   --zone-id <id>            Route 53 hosted zone to read the record set from
 *   --old <nameserver>        the currently authoritative server (default ns1.registrar.example)
 *   --profile <name>          AWS CLI profile (default: the ambient one)
 *   --allow-differ <n>:<t>    a name:type pair that is EXPECTED to differ, repeatable.
 *                             Use only for a record being deliberately cut over.
 *
 * Exit 0 only when every compared record matches on both sides.
 */

import { spawnSync } from 'node:child_process'
import { Resolver } from 'node:dns/promises'
import { Resolver as V4Resolver } from 'node:dns'

const args = process.argv.slice(2)
const argValue = (flag, fallback) => {
  const i = args.indexOf(flag)
  return i >= 0 && args[i + 1] ? args[i + 1] : fallback
}
const argAll = (flag) => args.reduce((acc, a, i) => (a === flag && args[i + 1] ? [...acc, args[i + 1]] : acc), [])

const ZONE_ID = argValue('--zone-id')
const OLD_NS = argValue('--old', 'ns1.registrar.example')
const PROFILE = argValue('--profile')
const ALLOW = new Set(argAll('--allow-differ').map((s) => s.toLowerCase()))

if (!ZONE_ID) {
  console.error('--zone-id is required. `aws route53 list-hosted-zones` prints it.')
  process.exit(2)
}

// SOA and NS at the apex legitimately differ - they are the delegation itself.
// Comparing them would fail every run and teach the operator to ignore the tool.
const NEVER_COMPARE = new Set(['SOA', 'NS'])

// Route 53 alias records surface as A/AAAA with an AliasTarget and have no
// literal value to compare; they are also, by definition, records that point at
// AWS and therefore cannot match a pre-migration answer.
const SUPPORTED = new Set(['A', 'AAAA', 'CNAME', 'MX', 'TXT', 'SRV', 'CAA', 'PTR'])

function aws(argv) {
  const full = PROFILE ? [...argv, '--profile', PROFILE] : argv
  const r = spawnSync('aws', full, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 })
  if (r.status !== 0) throw new Error(`aws ${argv[0]} ${argv[1]} failed:\n${r.stderr}`)
  return JSON.parse(r.stdout)
}

/** Resolve a nameserver hostname to an address, using the system resolver. */
async function nameserverAddress(host) {
  if (/^\d+\.\d+\.\d+\.\d+$/.test(host)) return host
  const sys = new Resolver()
  const [addr] = await sys.resolve4(host)
  if (!addr) throw new Error(`could not resolve nameserver ${host}`)
  return addr
}

function makeResolver(addr) {
  const r = new Resolver()
  r.setServers([addr])
  return r
}

/** One answer set, normalised so two servers' orderings compare equal. */
async function query(resolver, name, type) {
  try {
    switch (type) {
      case 'A': return (await resolver.resolve4(name)).sort()
      case 'AAAA': return (await resolver.resolve6(name)).sort()
      case 'CNAME': return (await resolver.resolveCname(name)).map((v) => v.toLowerCase().replace(/\.$/, '')).sort()
      case 'MX': return (await resolver.resolveMx(name)).map((m) => `${m.priority} ${m.exchange.toLowerCase().replace(/\.$/, '')}`).sort()
      // A TXT record arrives as an array of string chunks per record; a long
      // DKIM key is split at 255 bytes and the split point is a server choice,
      // so the chunks must be joined before comparing.
      case 'TXT': return (await resolver.resolveTxt(name)).map((chunks) => chunks.join('')).sort()
      case 'SRV': return (await resolver.resolveSrv(name)).map((s) => `${s.priority} ${s.weight} ${s.port} ${s.name.toLowerCase().replace(/\.$/, '')}`).sort()
      case 'CAA': return (await resolver.resolveCaa(name)).map((c) => JSON.stringify(c)).sort()
      case 'PTR': return (await resolver.resolvePtr(name)).sort()
      default: return null
    }
  } catch (err) {
    // ENODATA / ENOTFOUND are answers, not failures: "this server has nothing
    // for that name and type" is exactly what has to compare equal.
    if (['ENODATA', 'ENOTFOUND', 'NOTFOUND'].includes(err?.code)) return []
    throw err
  }
}

function listRecordSets(zoneId) {
  const out = []
  let next = null
  for (;;) {
    const argv = ['route53', 'list-resource-record-sets', '--hosted-zone-id', zoneId, '--max-items', '300', '--output', 'json']
    if (next) argv.push('--starting-token', next)
    const page = aws(argv)
    out.push(...page.ResourceRecordSets)
    next = page.NextToken || null
    if (!next) break
  }
  return out
}

const main = async () => {
  console.log(`[dns-parity] reading the record set out of ${ZONE_ID}`)
  const sets = listRecordSets(ZONE_ID)

  const oldAddr = await nameserverAddress(OLD_NS)
  const zone = aws(['route53', 'get-hosted-zone', '--id', ZONE_ID, '--output', 'json'])
  const newNsHost = zone.DelegationSet.NameServers[0]
  const newAddr = await nameserverAddress(newNsHost)

  console.log(`[dns-parity] old: ${OLD_NS} (${oldAddr})`)
  console.log(`[dns-parity] new: ${newNsHost} (${newAddr})`)
  console.log('')

  const oldR = makeResolver(oldAddr)
  const newR = makeResolver(newAddr)

  let compared = 0
  let mismatches = 0
  let skipped = 0

  for (const rs of sets) {
    const name = rs.Name.replace(/\.$/, '')
    const type = rs.Type
    const key = `${name}:${type}`.toLowerCase()

    if (NEVER_COMPARE.has(type)) { skipped++; continue }
    if (!SUPPORTED.has(type)) {
      console.log(`SKIP      ${name} ${type}   (type not compared by this script)`)
      skipped++
      continue
    }
    if (rs.AliasTarget) {
      console.log(`SKIP      ${name} ${type}   (Route 53 alias - points at AWS by construction, cannot match a pre-migration answer)`)
      skipped++
      continue
    }
    if (ALLOW.has(key)) {
      console.log(`ALLOWED   ${name} ${type}   (declared as deliberately differing)`)
      skipped++
      continue
    }

    const [a, b] = await Promise.all([query(oldR, name, type), query(newR, name, type)])
    compared++
    const same = JSON.stringify(a) === JSON.stringify(b)
    if (same) {
      console.log(`OK        ${name} ${type}   ${a.length} record(s)`)
    } else {
      mismatches++
      console.log(`MISMATCH  ${name} ${type}`)
      console.log(`            old: ${JSON.stringify(a)}`)
      console.log(`            new: ${JSON.stringify(b)}`)
    }
  }

  console.log('')
  console.log(`[dns-parity] ${compared} compared, ${mismatches} mismatched, ${skipped} skipped`)
  console.log('[dns-parity] REMINDER: this proves nothing about records that exist at')
  console.log('             the old provider and were never copied. Only the zone export')
  console.log('             covers that direction, and both halves are required.')

  if (mismatches > 0) {
    console.error('[dns-parity] do NOT switch the delegation while a record mismatches.')
    process.exit(1)
  }
}

main().catch((err) => {
  console.error(`[dns-parity] ${String(err?.stack ?? err)}`)
  process.exit(1)
})
