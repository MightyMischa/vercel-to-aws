#!/usr/bin/env node
/**
 * Replay a production data dump into this environment's database.
 *
 * Runs INSIDE the acme-dbtools-<env> task, because the RDS instance lives in
 * private subnets and nothing outside the VPC can reach it. The dump is fetched
 * from S3 rather than streamed from the source database: the legacy host's
 * firewall admits specific origins, and without a NAT gateway every RunTask
 * gets a fresh public IP, so the alternative is a firewall rule wide enough to
 * be worse than the problem.
 *
 * Two session settings the restore cannot work without, and both were found by
 * reading the schema rather than by a failed run:
 *
 *   session_replication_role = replica
 *     A --data-only dump has no reliable table order for circular foreign keys.
 *     This disables FK triggers for the session. `ALTER TABLE … DISABLE TRIGGER
 *     ALL` is the usual advice and it does NOT work here: it needs true
 *     superuser, and the RDS master is rds_superuser, which is not that.
 *
 *   app.bypass_rls = 'on'
 *     Every application table carries FORCE ROW LEVEL SECURITY, which applies
 *     to the table OWNER as well. Without this the policies would filter the
 *     import row by row - silently, since a policy does not error, it just
 *     matches nothing. The name is the one the policies themselves read
 *     (src/lib/rls-context.ts).
 *
 * The dump is expected to be --data-only --schema=public. Anything else drags
 * in CREATE EXTENSION pg_net (absent on RDS) and GRANTs to Supabase's roles
 * (absent on RDS), neither of which belongs in this environment.
 *
 * Usage, as a RunTask command override:
 *   node scripts/aws/restore-dump.mjs s3://<bucket>/<key>
 *   … --dry-run     fetch and report the size, restore nothing
 *
 * Connection comes from the PG* variables the task definition already injects.
 */

import { spawn } from 'node:child_process'
import { S3Client, GetObjectCommand } from '@aws-sdk/client-s3'

const REGION = process.env.AWS_REGION ?? 'eu-central-1'

const target = process.argv[2]
const dryRun = process.argv.includes('--dry-run')

const m = /^s3:\/\/([^/]+)\/(.+)$/.exec(target ?? '')
if (!m) {
  console.error('usage: node scripts/aws/restore-dump.mjs s3://<bucket>/<key> [--dry-run]')
  process.exit(2)
}
const [, Bucket, Key] = m

for (const v of ['PGHOST', 'PGUSER', 'PGPASSWORD', 'PGDATABASE']) {
  if (!process.env[v]) {
    console.error(`${v} is not set. This script expects the dbtools task definition's environment.`)
    process.exit(2)
  }
}

console.log(`[restore] target database ${process.env.PGHOST}/${process.env.PGDATABASE}`)
console.log(`[restore] fetching s3://${Bucket}/${Key}`)

const s3 = new S3Client({ region: REGION })
let body
try {
  const res = await s3.send(new GetObjectCommand({ Bucket, Key }))
  body = res.Body
  console.log(`[restore] object is ${res.ContentLength} bytes, ${res.ContentType ?? 'no content-type'}`)
} catch (e) {
  console.error('[restore] could not fetch the dump:', e.name, e.message)
  process.exit(2)
}

if (dryRun) {
  // Drain so the connection closes cleanly, and count what we would have fed in.
  let bytes = 0
  for await (const chunk of body) bytes += chunk.length
  console.log(`[restore] --dry-run: ${bytes} bytes readable, nothing was written.`)
  process.exit(0)
}

// A single transaction: a half-restored database is worse than an empty one,
// and at this size there is no reason to stream it in pieces.
const preamble = [
  'BEGIN;',
  "SET session_replication_role = 'replica';",
  "SET app.bypass_rls = 'on';",
  '',
].join('\n')

const psql = spawn('psql', ['-v', 'ON_ERROR_STOP=1', '-q', '--single-transaction'], {
  stdio: ['pipe', 'inherit', 'inherit'],
  env: process.env,
})

// --single-transaction already wraps it, so the preamble must not open its own.
psql.stdin.write(preamble.replace('BEGIN;\n', ''))

let bytes = 0
body.on('data', (c) => { bytes += c.length })
body.pipe(psql.stdin)

const code = await new Promise((resolve) => psql.on('close', resolve))
if (code !== 0) {
  console.error(`[restore] FAILED - psql exited ${code} after ${bytes} bytes. The transaction rolled back.`)
  process.exit(1)
}

console.log(`[restore] OK - ${bytes} bytes replayed in one transaction.`)
console.log('[restore] Next: the four gates, and rls-cross-tenant-probe.mjs LAST -')
console.log('[restore] its cleanup used to revoke acme_app\'s login unconditionally.')
