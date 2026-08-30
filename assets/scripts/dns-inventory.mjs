#!/usr/bin/env node
/**
 * Inventory of everything the current nameservers will admit to, asked
 * directly of ns5/ns2.registrar.example rather than a resolver cache.
 *
 * This does NOT replace the KAS table. Probing only finds what you knew to ask
 * for, and the records that break things quietly are the ones nobody thinks of.
 * It exists so the manual step is "compare and add what is missing" instead of
 * "transcribe twenty rows correctly", which is where the mistakes come from.
 *
 * Usage:
 *   node C:/tmp/dns-inventory.mjs [domain] [--ns ns1.registrar.example]
 */

import { Resolver } from 'node:dns/promises'

const args = process.argv.slice(2)
const domain = args.find((a) => !a.startsWith('--')) ?? 'example.com'
const nsFlag = args.indexOf('--ns')
const nsHost = nsFlag > -1 ? args[nsFlag + 1] : 'ns1.registrar.example'

// Names worth asking about: the ones this application and its mail actually
// use, plus the usual hosting furniture. Anything outside this list is exactly
// what the KAS table is for.
const NAMES = [
  '', 'www', 'app', 'app-staging', 'staging', 'api', 'cdn', 'static', 'assets',
  'mail', 'smtp', 'imap', 'pop', 'webmail', 'send', 'ftp', 'sftp',
  'autodiscover', 'autoconfig', '_dmarc', 'blog', 'docs', 'status', 'm',
  'resend._domainkey', 'default._domainkey', 'google._domainkey', 'k1._domainkey',
  's1._domainkey', 's2._domainkey', 'dkim._domainkey', '_acme-challenge',
]

const TYPES_APEX = ['SOA', 'NS', 'A', 'AAAA', 'MX', 'TXT', 'CAA']
const TYPES_SUB = ['CNAME', 'A', 'AAAA', 'MX', 'TXT']

const resolver = new Resolver({ timeout: 5000, tries: 2 })

async function main() {
  // Resolve the nameserver's own address first: Resolver.setServers wants an
  // IP, and handing it a hostname fails in a way that reads like "the record
  // does not exist" rather than "the nameserver was never asked".
  const sys = new Resolver()
  let nsIps
  try {
    nsIps = await sys.resolve4(nsHost)
  } catch (e) {
    console.error(`could not resolve the nameserver ${nsHost}: ${e.code ?? e.message}`)
    process.exit(2)
  }
  resolver.setServers(nsIps)
  console.log(`asking ${nsHost} (${nsIps[0]}) about ${domain}\n`)

  const rows = []

  for (const label of NAMES) {
    const fqdn = label ? `${label}.${domain}` : domain
    const types = label ? TYPES_SUB : TYPES_APEX
    for (const type of types) {
      let answer
      try {
        answer = await resolver.resolve(fqdn, type)
      } catch {
        continue // NODATA / NXDOMAIN - nothing to report
      }
      if (!answer || (Array.isArray(answer) && answer.length === 0)) continue

      for (const rec of Array.isArray(answer) ? answer : [answer]) {
        let value
        if (type === 'MX') value = `${rec.priority} ${rec.exchange}`
        else if (type === 'TXT') value = (Array.isArray(rec) ? rec.join('') : rec)
        else if (type === 'SOA') value = `${rec.nsname} ${rec.hostmaster} serial=${rec.serial}`
        else if (type === 'CAA') value = `${rec.critical} ${rec.issue ?? rec.issuewild ?? rec.iodef ?? ''}`.trim()
        else value = typeof rec === 'object' ? JSON.stringify(rec) : String(rec)
        rows.push({ name: fqdn, type, value })
      }
    }
  }

  const w = Math.max(...rows.map((r) => r.name.length), 4)
  for (const r of rows) {
    // Long TXT values (DKIM) wrap badly in a terminal; keep them on one line so
    // the output can be pasted straight into a comparison.
    console.log(`${r.name.padEnd(w)}  ${r.type.padEnd(5)}  ${r.value}`)
  }

  console.log(`\n${rows.length} record(s) found across ${NAMES.length} probed names.`)
  console.log('\nThis is a FLOOR, not the zone. Open KAS -> Tools -> DNS-Einstellungen ->')
  console.log(`Bearbeiten for ${domain} and add every row the table has that is missing above.`)

  const apexCaa = rows.some((r) => r.name === domain && r.type === 'CAA')
  console.log(apexCaa
    ? '\nNote: the apex publishes CAA - check that it admits amazon.com before ACM issues.'
    : '\nNote: the apex publishes no CAA, so ACM can issue once the zone moves.')
}

main().catch((e) => { console.error(e.message); process.exit(2) })
