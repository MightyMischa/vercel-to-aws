#!/usr/bin/env node
/**
 * Emit terraform/prod/platform/dns.auto.tfvars from the LIVE zone.
 *
 * The record NAMES come from the KAS table (the authoritative list -- probing
 * only finds what you knew to ask for). The VALUES are read back from
 * ns1.registrar.example, because a 410-character DKIM key transcribed by hand is a
 * silent mail outage waiting for the next renewal.
 *
 * TXT chunking is the trap this handles. Route 53 rejects a single character
 * string over 255 bytes, and `sel1._domainkey` is 410 -- it already
 * lives in DNS as two chunks. The AWS provider does not split for you, so a
 * long value must arrive pre-quoted as "part1" "part2" inside one record value.
 * Short values are emitted bare and the provider quotes them.
 *
 * Usage: node C:/tmp/gen-dns-tfvars.mjs > dns.auto.tfvars
 */

import { Resolver } from 'node:dns/promises'

const DOMAIN = 'example.com'
const NS = 'ns1.registrar.example'

// Exactly the 17 rows of the KAS table, in its order. Apex rows carry ''.
const WANTED = [
  { label: '', type: 'A' },
  { label: 'db', type: 'A' },
  { label: 'studio', type: 'A' },
  { label: '_96dbcf7f87386e8cf906c3dc35f3327e.app-staging', type: 'CNAME' },
  { label: 'app', type: 'CNAME' },
  { label: 'app-staging', type: 'CNAME' },
  { label: 'www', type: 'CNAME' },
  { label: '', type: 'MX' },
  { label: 'send', type: 'MX' },
  { label: '', type: 'TXT' },
  { label: '_dmarc', type: 'TXT' },
  { label: '_vercel', type: 'TXT' },
  { label: 'sel1._domainkey', type: 'TXT' },
  { label: 'resend._domainkey', type: 'TXT' },
  { label: 'send', type: 'TXT' },
]

const TTL = 300

const sys = new Resolver()
const ips = await sys.resolve4(NS)
const r = new Resolver({ timeout: 8000, tries: 2 })
r.setServers(ips)

function txtValue(rec) {
  // node returns a TXT record as an array of its wire chunks. Preserve that
  // split: it is what the current nameserver actually serves, and reproducing
  // it keeps the DKIM signature byte-identical after the move.
  const chunks = Array.isArray(rec) ? rec : [rec]
  const joined = chunks.join('')
  if (joined.length <= 255) return JSON.stringify(joined)

  // Over 255 the value must arrive as several quoted character-strings inside
  // ONE value, separated by a SPACE:  "String 1" "String 2"
  // (Route 53 developer guide, "Entering TXT record values"). Concatenating
  // them without the space is rejected, which is what failed the first apply.
  // The space is presentation only - a resolver joins the chunks with nothing
  // between them, so the reassembled key stays byte-identical.
  return JSON.stringify(chunks.map((c) => `"${c}"`).join(' '))
}

const out = []
out.push('# GENERATED from the live example.com zone on ns1.registrar.example, against the')
out.push('# 17-row KAS table (Tools -> DNS-Einstellungen). Do not hand-edit values:')
out.push('# regenerate with scripts/aws/gen-dns-tfvars.mjs and diff.')
out.push('#')
out.push('# The apex NS and SOA are deliberately absent - Route 53 creates them with the')
out.push('# zone, and declaring them here fights the delegation (variables.tf validates it).')
out.push('')
out.push('dns_zone_enabled = true')
out.push('')
out.push('dns_records = {')

let count = 0
for (const w of WANTED) {
  const fqdn = w.label ? `${w.label}.${DOMAIN}` : DOMAIN
  let answer
  try {
    answer = await r.resolve(fqdn, w.type)
  } catch (e) {
    console.error(`MISSING ${fqdn} ${w.type}: ${e.code ?? e.message}`)
    process.exitCode = 1
    continue
  }

  let values
  if (w.type === 'MX') values = answer.map((a) => `"${a.priority} ${a.exchange}."`)
  else if (w.type === 'TXT') values = answer.map(txtValue)
  else if (w.type === 'CNAME') values = answer.map((a) => `"${a}."`)
  else values = answer.map((a) => `"${a}"`)

  const key = `${fqdn} ${w.type}`
  out.push(`  "${key}" = {`)
  out.push(`    name   = "${fqdn}"`)
  out.push(`    type   = "${w.type}"`)
  out.push(`    ttl    = ${TTL}`)
  out.push(`    values = [${values.join(', ')}]`)
  out.push('  }')
  count++
}

out.push('}')
console.log(out.join('\n'))
console.error(`\n${count} record set(s) emitted from ${WANTED.length} requested.`)
