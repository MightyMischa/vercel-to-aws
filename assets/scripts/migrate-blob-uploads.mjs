#!/usr/bin/env node
/**
 * Move the drill uploads out of Vercel Blob and into the production S3 bucket,
 * then point the database at the copies.
 *
 * Why this exists
 * ---------------
 * `pg_dump` moves rows, not what they point at. `POST /api/drills/[drillId]/upload`
 * uses the `vercel-blob` fallback, so `Drill.thumbnailUrl` and `Drill.mediaUrls[]`
 * hold ABSOLUTE `*.vercel-blob.com` URLs. Switching Vercel off after the cutover
 * takes the Blob store with it, and every one of those URLs becomes a 404 that no
 * rollback step restores.
 *
 * The order is the safety
 * -----------------------
 * Two phases, and they are separate on purpose.
 *
 *   copy    reads the LEGACY database (read-only, server-pinned), downloads each
 *           blob over plain HTTPS - they are public, so no Blob credential is
 *           needed - and puts it in the S3 bucket under the key the application
 *           would have used. Safe to run repeatedly; an object already present
 *           and the same size is skipped.
 *
 *   rewrite updates the NEW database, after the restore. Never the legacy one:
 *           that database is the rollback, and rewriting it to point at S3 would
 *           quietly make the rollback depend on the thing being rolled back from.
 *
 * So: copy any time, rewrite only after P6.
 *
 * Usage:
 *   LEGACY_DATABASE_URL=postgresql://…  node scripts/aws/migrate-blob-uploads.mjs copy --dry-run
 *   LEGACY_DATABASE_URL=postgresql://…  node scripts/aws/migrate-blob-uploads.mjs copy
 *   TARGET_DATABASE_URL=postgresql://…  node scripts/aws/migrate-blob-uploads.mjs rewrite --dry-run
 *   TARGET_DATABASE_URL=postgresql://…  node scripts/aws/migrate-blob-uploads.mjs rewrite
 *
 * Requires `psql` and `aws` on PATH. Neither URL is ever printed.
 */

import { execFileSync } from 'node:child_process'
import { mkdtempSync, writeFileSync, rmSync, statSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const BUCKET = process.env.UPLOADS_BUCKET ?? 'acme-uploads-prod-111111111111'
const REGION = process.env.AWS_REGION ?? 'eu-central-1'
const PREFIX = 'uploads'

const mode = process.argv[2]
const dryRun = process.argv.includes('--dry-run')
if (!['copy', 'rewrite'].includes(mode)) {
  console.error('usage: migrate-blob-uploads.mjs <copy|rewrite> [--dry-run]')
  process.exit(2)
}

const url = mode === 'copy' ? process.env.LEGACY_DATABASE_URL : process.env.TARGET_DATABASE_URL
if (!url) {
  console.error(`${mode === 'copy' ? 'LEGACY' : 'TARGET'}_DATABASE_URL is required.`)
  process.exit(2)
}

/**
 * Discrete PG* variables: psql does not expand a URI in PGDATABASE, and a URI in
 * argv is world-readable. The copy phase additionally pins the session read-only
 * at the SERVER, so a bug in this file cannot write to the live database.
 */
function pgEnv(raw, readOnly) {
  let u
  try { u = new URL(raw) } catch { console.error('not a valid database URL.'); process.exit(2) }
  const env = {
    PGHOST: u.hostname,
    PGPORT: u.port || '5432',
    PGUSER: decodeURIComponent(u.username),
    PGPASSWORD: decodeURIComponent(u.password),
    PGDATABASE: u.pathname.replace(/^\//, '') || 'postgres',
    PGSSLMODE: u.searchParams.get('sslmode') ?? 'prefer',
    PGCONNECT_TIMEOUT: '15',
  }
  if (readOnly) env.PGOPTIONS = '-c default_transaction_read_only=on'
  return env
}

const env = pgEnv(url, mode === 'copy')

function psql(sql) {
  try {
    return execFileSync('psql', ['-At', '-w', '-v', 'ON_ERROR_STOP=1', '-c', sql], {
      encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 60000,
      env: { ...process.env, ...env },
    })
  } catch (e) {
    console.error('query failed:', String(e.stderr ?? e.message).trim().split('\n')[0])
    process.exit(2)
  }
}

function aws(args) {
  return execFileSync('aws', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 120000 })
}

// --- shared: the URL -> key mapping -----------------------------------------
//
// The application's own convention, from src/lib/storage/object-store.ts: the
// key is `drills/<clubId>/<drillId>/<file>` under an `uploads/` prefix, and the
// public form is the relative `/uploads/<key>`. A blob URL ends in the same
// filename, so the tail is what carries over.
function keyFor(drillId, clubId, blobUrl) {
  const file = decodeURIComponent(new URL(blobUrl).pathname.split('/').pop() || '')
  if (!file || !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(file)) return null
  return `${PREFIX}/drills/${clubId}/${drillId}/${file}`
}

// BOTH hosts. `@vercel/blob` returns `<store>.public.blob.vercel-storage.com`
// for stores created since the rename, and `*.vercel-blob.com` for older ones -
// src/lib/csp.ts allows both for exactly that reason. Matching only one would
// silently leave half the rows behind, and "silently" is the whole problem here.
const BLOB_HOST = /^https?:\/\/[^/]*(vercel-blob\.com|blob\.vercel-storage\.com)\//
const isBlob = (s) => typeof s === 'string' && BLOB_HOST.test(s)

// --- enumerate ---------------------------------------------------------------

function collect() {
  // One row per (drill, column, index, url).
  //
  // mediaUrls is `Json?` in Prisma and therefore JSONB, not text[] - so it needs
  // jsonb_array_elements_text, and a jsonb_typeof guard because the column is
  // nullable and nothing at the database level forces it to hold an array.
  // Assuming text[] here failed with "function unnest(jsonb) does not exist",
  // which at least fails loudly; the guard is for the case that would not.
  const sql = `
    SELECT d.id, d."clubId", 'thumbnailUrl', 0, d."thumbnailUrl"
      FROM "Drill" d
     WHERE d."thumbnailUrl" LIKE '%vercel-blob.com%'
        OR d."thumbnailUrl" LIKE '%blob.vercel-storage.com%'
    UNION ALL
    SELECT d.id, d."clubId", 'mediaUrls', u.ord - 1, u.val
      FROM "Drill" d,
           LATERAL jsonb_array_elements_text(d."mediaUrls") WITH ORDINALITY AS u(val, ord)
     WHERE jsonb_typeof(d."mediaUrls") = 'array'
       AND (u.val LIKE '%vercel-blob.com%' OR u.val LIKE '%blob.vercel-storage.com%')
  `.replace(/\s+/g, ' ')
  const out = psql(`COPY (${sql}) TO STDOUT WITH (FORMAT csv)`)
  const rows = []
  for (const line of out.split(/\r?\n/)) {
    if (!line.trim()) continue
    // The columns are ids, a literal, an integer and a URL - none can contain a
    // comma or a quote, so a plain split is honest here rather than clever.
    const [id, clubId, column, index, blobUrl] = line.split(',')
    if (!isBlob(blobUrl)) continue
    rows.push({ id, clubId, column, index: Number(index), blobUrl })
  }
  return rows
}

// --- copy --------------------------------------------------------------------

async function copy() {
  const rows = collect()
  if (rows.length === 0) {
    console.log('No vercel-blob URLs in Drill. Nothing to copy.')
    return
  }

  const drills = new Set(rows.map((r) => r.id))
  console.log(`${rows.length} blob reference(s) across ${drills.size} drill(s)\n`)

  let copied = 0, skipped = 0, failed = 0, bytes = 0
  const dir = mkdtempSync(join(tmpdir(), 'kz-blob-'))

  try {
    for (const r of rows) {
      const key = keyFor(r.id, r.clubId, r.blobUrl)
      if (!key) {
        console.log(`  SKIP  ${r.id} ${r.column}[${r.index}] - filename not usable as a key`)
        failed++
        continue
      }

      // Already there and the same size? Then this has run before.
      let head = null
      try { head = JSON.parse(aws(['s3api', 'head-object', '--bucket', BUCKET, '--key', key, '--region', REGION, '--output', 'json'])) } catch { /* absent */ }

      const res = await fetch(r.blobUrl)
      if (!res.ok) {
        console.log(`  FAIL  ${key} - blob returned ${res.status}`)
        failed++
        continue
      }
      const buf = Buffer.from(await res.arrayBuffer())
      const type = res.headers.get('content-type') ?? 'application/octet-stream'

      if (head && head.ContentLength === buf.length) {
        console.log(`  have  ${key} (${buf.length} B)`)
        skipped++
        continue
      }

      if (dryRun) {
        console.log(`  would copy  ${key} (${buf.length} B, ${type})`)
        bytes += buf.length
        copied++
        continue
      }

      const tmp = join(dir, 'obj')
      writeFileSync(tmp, buf)
      aws(['s3api', 'put-object', '--bucket', BUCKET, '--key', key, '--region', REGION,
        '--body', tmp, '--content-type', type,
        // Matches what the app sets for its own uploads.
        '--cache-control', 'public, max-age=31536000, immutable'])
      console.log(`  copied  ${key} (${statSync(tmp).size} B, ${type})`)
      bytes += buf.length
      copied++
    }
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }

  console.log(`\n${copied} ${dryRun ? 'would be copied' : 'copied'}, ${skipped} already present, ${failed} failed`)
  console.log(`${(bytes / 1024 / 1024).toFixed(1)} MiB`)
  if (failed) {
    console.log('\nA failure here must be resolved BEFORE rewrite: rewriting a row whose')
    console.log('object did not copy replaces a working URL with a 404.')
    process.exit(1)
  }
  console.log('\nNext, AFTER the data restore:')
  console.log('  TARGET_DATABASE_URL=… node scripts/aws/migrate-blob-uploads.mjs rewrite --dry-run')
}

// --- rewrite -----------------------------------------------------------------

function rewrite() {
  const rows = collect()
  if (rows.length === 0) {
    console.log('No vercel-blob URLs in Drill. Nothing to rewrite.')
    return
  }

  // Refuse to rewrite a row whose object is not in the bucket. Doing it the
  // other way round trades a URL that works for one that does not.
  const missing = []
  for (const r of rows) {
    const key = keyFor(r.id, r.clubId, r.blobUrl)
    if (!key) { missing.push(`${r.id} ${r.column}[${r.index}]`); continue }
    try { aws(['s3api', 'head-object', '--bucket', BUCKET, '--key', key, '--region', REGION, '--output', 'json']) }
    catch { missing.push(key) }
  }
  if (missing.length) {
    console.error(`refusing to rewrite: ${missing.length} object(s) are not in ${BUCKET}:`)
    for (const m of missing.slice(0, 10)) console.error(`  ${m}`)
    console.error('\nRun the copy phase first.')
    process.exit(1)
  }
  console.log(`all ${rows.length} object(s) present in ${BUCKET}`)

  const statements = []
  for (const r of rows) {
    const key = keyFor(r.id, r.clubId, r.blobUrl)
    const rel = `/${key}`
    if (r.column === 'thumbnailUrl') {
      statements.push(`UPDATE "Drill" SET "thumbnailUrl" = '${rel}' WHERE id = '${r.id}' AND "thumbnailUrl" = '${r.blobUrl}';`)
    } else {
      // Positional jsonb_set, guarded by the value that was read: a concurrent
      // change to this element makes the WHERE miss and the row is left alone,
      // rather than being overwritten with a mapping derived from stale input.
      statements.push(
        `UPDATE "Drill" SET "mediaUrls" = jsonb_set("mediaUrls", '{${r.index}}', to_jsonb('${rel}'::text))` +
          ` WHERE id = '${r.id}' AND "mediaUrls"->>${r.index} = '${r.blobUrl}';`,
      )
    }
  }

  if (dryRun) {
    console.log(`\n${statements.length} statement(s) would run. First three:`)
    for (const s of statements.slice(0, 3)) console.log(`  ${s}`)
    return
  }

  // One transaction: a half-rewritten table is worse than either end state.
  const sql = ['BEGIN;', ...statements, 'COMMIT;'].join('\n')
  psql(sql)
  console.log(`\n${statements.length} row reference(s) rewritten to /${PREFIX}/… in one transaction.`)
  console.log('The Vercel Blob store can now be retired.')
}

if (mode === 'copy') await copy()
else rewrite()
