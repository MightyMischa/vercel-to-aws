#!/usr/bin/env node
/**
 * Schema drift between production as it stands today and production as
 * `prisma/migrations` would build it - the phase-6 P5 question, answered
 * without needing the AWS environment to exist yet.
 *
 * Why it runs locally instead of inside the VPC
 * --------------------------------------------
 * The obvious place is the `dbtools` task: it is the only thing that can reach
 * the new RDS instance, which lives in private subnets. But the comparison does
 * not actually need the new instance - it needs the SCHEMA the migrations
 * produce, and that is reproducible anywhere there is an empty Postgres. Doing
 * it here removes three dependencies from the critical path: the prod account
 * existing, the legacy host's firewall admitting a per-task public IP (there is
 * no NAT gateway, so every RunTask gets a new one), and a temporary secret
 * holding the legacy connection string.
 *
 * What it produces, and why two comparisons rather than one
 * --------------------------------------------------------
 *   1. `prisma migrate diff` between the two databases, both directions. This
 *      is the actionable SQL, and it is what a data-only restore would trip
 *      over. It only sees what Prisma models: tables, columns, indexes,
 *      constraints, enums.
 *   2. A normalised textual diff of `pg_dump --schema-only` from both. This is
 *      the one that matters for THIS application, because the security model
 *      lives in objects Prisma cannot see: RLS policies, `FORCE ROW LEVEL
 *      SECURITY` flags, functions, triggers and grants, all created by raw SQL
 *      inside the RLS wave migrations. A clean `prisma migrate diff` says
 *      nothing at all about whether a policy is missing.
 *
 * The legacy database is only ever READ (`pg_dump --schema-only`), and its URL
 * is never printed, logged or written to an artefact.
 *
 * Usage:
 *   LEGACY_DATABASE_URL=postgresql://... node scripts/aws/schema-drift-report.mjs
 *
 * Options:
 *   --out <dir>       where the artefacts land (default: docs/operations)
 *   --keep            leave both containers running for manual inspection
 *
 * Requires Docker. Exit 0 when the report was produced - a dirty diff is a
 * finding, not a failure, so the exit code says "the comparison ran", never
 * "the schemas match".
 */

import { spawnSync } from 'node:child_process'
import { mkdtempSync, writeFileSync, readFileSync, rmSync, mkdirSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const LEGACY_URL = process.env.LEGACY_DATABASE_URL
if (!LEGACY_URL) {
  console.error('LEGACY_DATABASE_URL is required (the CURRENT production database; it is only read).')
  console.error('Put it in a file outside the repository and source it, so it never reaches a shell history.')
  process.exit(2)
}

const args = process.argv.slice(2)
const argValue = (flag, fallback) => {
  const i = args.indexOf(flag)
  return i >= 0 && args[i + 1] ? args[i + 1] : fallback
}
const OUT_DIR = argValue('--out', 'docs/operations')
const KEEP = args.includes('--keep')

// The engine the new RDS runs (assessment §12, decided 2026-08-27). Both
// throwaway databases use it, so the comparison is against the version
// production is moving TO, not the one it is on.
const TARGET_IMAGE = 'postgres:17'

// 55432 is reserved by Windows' excluded port ranges on this machine, hence the
// offset. Two fixed ports rather than dynamic ones so the URLs below are
// readable in an error message.
const FRESH_PORT = 55440
const CLONE_PORT = 55441
const FRESH_NAME = 'acme-drift-fresh'
const CLONE_NAME = 'acme-drift-legacy-clone'
const PW = 'drift'

// THREE forms of the same connection, and mixing them up is the first thing
// that goes wrong:
//  - Prisma wants `?schema=public`; libpq rejects it outright with
//    `invalid URI query parameter: "schema"`, so pg_dump and psql must never
//    see it. The same applies to every other Prisma-only parameter a real
//    production URL is likely to carry (pgbouncer, connection_limit, ...).
//  - Prisma runs on the HOST and reaches the containers on 127.0.0.1.
//  - pg_dump and psql run INSIDE a container and reach the host databases at
//    host.docker.internal. `--network host` is not a portable substitute on
//    Docker Desktop.
const prismaUrl = (port) => `postgresql://postgres:${PW}@127.0.0.1:${port}/acme?schema=public`
const pgUrlFromContainer = (port) => `postgresql://postgres:${PW}@host.docker.internal:${port}/acme`

/** Drop the parameters libpq does not know, so a real Prisma URL can be passed in verbatim. */
const PRISMA_ONLY_PARAMS = [
  'schema', 'pgbouncer', 'connection_limit', 'pool_timeout', 'socket_timeout',
  'statement_cache_size', 'sslidentity', 'sslpassword',
]
function toLibpqUrl(url) {
  const u = new URL(url)
  for (const p of PRISMA_ONLY_PARAMS) u.searchParams.delete(p)
  return u.toString()
}

const stamp = new Date().toISOString().slice(0, 10)
const work = mkdtempSync(join(tmpdir(), 'acme-drift-'))

function run(cmd, argv, opts = {}) {
  const r = spawnSync(cmd, argv, { encoding: 'utf8', maxBuffer: 256 * 1024 * 1024, ...opts })
  if (r.error) throw r.error
  return r
}

function mustRun(cmd, argv, what, opts = {}) {
  const r = run(cmd, argv, opts)
  if (r.status !== 0) {
    // Never echo argv: it can carry a connection string.
    throw new Error(`${what} failed (exit ${r.status})\n${(r.stderr || '').slice(0, 4000)}`)
  }
  return r.stdout
}

/** Blocking sleep, so the readiness loop stays synchronous like the rest. */
function sleepSync(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms)
}

function docker(argv, opts) {
  return mustRun('docker', argv, `docker ${argv[0]}`, opts)
}

function removeContainer(name) {
  run('docker', ['rm', '-f', name], { stdio: 'ignore' })
}

function startPostgres(name, port) {
  removeContainer(name)
  docker([
    'run', '-d', '--name', name,
    '-e', `POSTGRES_PASSWORD=${PW}`,
    '-e', 'POSTGRES_DB=acme',
    '-p', `${port}:5432`,
    TARGET_IMAGE,
  ])
  for (let i = 0; i < 60; i++) {
    const r = run('docker', ['exec', name, 'pg_isready', '-U', 'postgres', '-d', 'acme'])
    if (r.status === 0) return
    sleepSync(1000)
  }
  throw new Error(`${name} did not become ready within 60 s`)
}

// The roles the RLS wave migrations create. They have to exist in the clone
// container BEFORE production's dump is replayed into it, or every GRANT in
// that dump aborts the restore under ON_ERROR_STOP.
/**
 * Roles the restore needs are DERIVED FROM THE DUMP, not listed here.
 *
 * A hardcoded list was tried and failed three times in a row - first `anon`,
 * then `service_role`, then `supabase_admin`, each one a separate run and each
 * one only discovered by the restore dying on it. They appear in different
 * syntax (`GRANT … TO x`, `ALTER DEFAULT PRIVILEGES FOR ROLE x`), so grepping
 * for one form finds one subset. Reading them out of the dump is the only
 * version that cannot go stale when production grows another grantee.
 *
 * Worth carrying into P6: the SAME dump is restored into RDS, where none of
 * Supabase's roles exist either. Create them empty and NOLOGIN, or strip the
 * grants - but decide it before the cutover window rather than inside it.
 */
function rolesReferencedBy(dump) {
  const found = new Set()
  // The bug this replaces was NOT the word boundaries - it was a doubled
  // backslash in \s+, so the pattern demanded a literal backslash after the
  // keyword and matched nothing, reporting "0 roles" as if the dump had none.
  const re = /(?:^|\s)(?:TO|FOR ROLE|GRANTED BY)\s+([A-Za-z_][A-Za-z0-9_]*)/gm
  let m
  while ((m = re.exec(dump)) !== null) found.add(m[1])
  // Keywords that follow TO in other statements, and roles the server always has.
  for (const skip of ['PUBLIC', 'public', 'postgres', 'CURRENT_USER', 'SESSION_USER', 'GROUP']) {
    found.delete(skip)
  }
  return [...found].sort()
}

/**
 * pg_dump --schema-only, run inside a container so nothing has to be installed.
 *
 * `--no-acl` is deliberately NOT passed. It is the obvious flag to reach for and
 * it would quietly make this whole report blind to the thing it exists for:
 * `--no-acl` omits GRANT and REVOKE, and the grants to acme_app are half of
 * what "did production get the RLS wave migrations" means. `--no-owner` IS
 * passed - ownership is not compared here (check-app-role-grants.js covers the
 * app role directly), and without it the restore below fails on roles the dump
 * references but the throwaway container never had a reason to own anything as.
 *
 * `--schema=public` is the other deliberate one, and it took a failed run to
 * find. Production is hosted on Supabase, so the database also carries `auth`,
 * `storage`, `realtime`, `vault`, `net` and the extensions behind them -
 * pg_net, pgsodium, pgjwt, pg_graphql, supabase_vault. A full dump therefore
 * opens with `CREATE EXTENSION pg_net`, and a stock postgres:17 answers
 * `extension "pg_net" is not available`. So does RDS, which is the part that
 * matters: the same dump would fail the same way mid-cutover.
 *
 * Restricting to `public` is not a workaround, it is the correct scope, and it
 * was verified rather than assumed. Against production: no public function
 * calls any of those extensions, no column default does, 0 of 115 RLS policies
 * reference `auth.*` (they use current_setting('app.club_id')), and there are 0
 * foreign keys from public into a Supabase schema. The application is `public`
 * and nothing else.
 */
function dumpSchema(url) {
  return mustRun('docker', [
    'run', '--rm', '--add-host', 'host.docker.internal:host-gateway',
    '-e', `PGURL=${toLibpqUrl(url)}`, TARGET_IMAGE,
    'sh', '-c', 'pg_dump --schema-only --no-owner --schema=public "$PGURL"',
  ], 'pg_dump --schema-only --schema=public')
}

/**
 * Create the grant targets so production's dump can be replayed verbatim, and
 * clear the schema the dump is about to create.
 *
 * A `--schema=public` dump opens with `CREATE SCHEMA public`, and a fresh
 * postgres image already has one - the restore then dies on
 * `schema "public" already exists` before a single table is created. Dropping
 * it first is the honest fix: this container exists only to hold production's
 * schema, so there is nothing to preserve, and anything left behind would show
 * up in the diff as drift that is not drift.
 */
function seedRoles(port, roles) {
  const sql = 'DROP SCHEMA IF EXISTS public CASCADE; '
    + roles.map((r) => `DO $$BEGIN CREATE ROLE ${r} NOLOGIN; EXCEPTION WHEN duplicate_object THEN NULL; END$$;`).join(' ')
  const r = run('docker', [
    'run', '--rm', '-i', '--add-host', 'host.docker.internal:host-gateway',
    '-e', `PGURL=${pgUrlFromContainer(port)}`, TARGET_IMAGE,
    'sh', '-c', 'psql -v ON_ERROR_STOP=1 -q "$PGURL"',
  ], { input: sql })
  if (r.status !== 0) throw new Error('seeding roles failed: ' + (r.stderr || '').slice(0, 2000))
}

/**
 * Strip the parts of a dump that differ for reasons that are not drift: the
 * server version banner, the dump timestamp, and blank/comment noise. Without
 * this the textual diff is dominated by a PG15-vs-PG17 header.
 */
function normaliseDump(sql) {
  return sql
    .split('\n')
    .filter((l) => {
      const t = l.trim()
      if (t === '') return false
      if (t.startsWith('--')) return false
      if (t.startsWith('SET ')) return false
      if (t.startsWith('SELECT pg_catalog.set_config')) return false
      return true
    })
    .map((l) => l.replace(/\s+$/, ''))
    .join('\n')
}

let failed = false
try {
  console.log(`[drift] work dir: ${work}`)
  console.log(`[drift] pulling ${TARGET_IMAGE} if needed`)
  // One image for everything: pg_dump 17 reading a 15 server is the supported
  // direction, and both throwaway databases run the version production is
  // moving TO. A postgres:15 image is never needed.
  docker(['pull', '-q', TARGET_IMAGE])

  // --- 1. The schema the migrations produce -------------------------------
  console.log('[drift] starting the fresh database and replaying every migration')
  startPostgres(FRESH_NAME, FRESH_PORT)
  const freshUrl = prismaUrl(FRESH_PORT)
  mustRun('npx', ['prisma', 'migrate', 'deploy'], 'prisma migrate deploy', {
    env: { ...process.env, DATABASE_URL: freshUrl, DATABASE_MIGRATE_URL: freshUrl },
    stdio: ['ignore', 'inherit', 'pipe'],
    shell: process.platform === 'win32',
  })

  // --- 2. Production's schema, cloned ------------------------------------
  // pg_dump from the newer client against the older server is the supported
  // direction; the reverse is not. So the dump runs from the TARGET image.
  console.log('[drift] dumping the production schema (read-only) and cloning it')
  const legacyDump = dumpSchema(LEGACY_URL)
  writeFileSync(join(work, 'legacy-schema.sql'), legacyDump, 'utf8')

  const roles = rolesReferencedBy(legacyDump)
  console.log(`[drift] dump grants to ${roles.length} role(s): ${roles.join(', ')}`)
  startPostgres(CLONE_NAME, CLONE_PORT)
  seedRoles(CLONE_PORT, roles)
  const cloneUrl = prismaUrl(CLONE_PORT)
  const restore = run('docker', [
    'run', '--rm', '-i', '--add-host', 'host.docker.internal:host-gateway',
    '-e', `PGURL=${pgUrlFromContainer(CLONE_PORT)}`, TARGET_IMAGE,
    'sh', '-c', 'psql -v ON_ERROR_STOP=1 -q "$PGURL"',
  ], { input: legacyDump })
  if (restore.status !== 0) {
    // Worth surfacing rather than swallowing: a schema dump that will not
    // replay into an empty PG17 is itself a finding about the migration target.
    throw new Error(`restoring the production schema into ${TARGET_IMAGE} failed:\n${(restore.stderr || '').slice(0, 6000)}`)
  }

  // --- 3. The Prisma-visible diff, both directions ------------------------
  console.log('[drift] prisma migrate diff, both directions')
  const diff = (from, to) =>
    mustRun('npx', [
      'prisma', 'migrate', 'diff',
      '--from-url', from, '--to-url', to, '--script',
    ], 'prisma migrate diff', { shell: process.platform === 'win32' })

  const freshToLegacy = diff(freshUrl, cloneUrl)
  const legacyToFresh = diff(cloneUrl, freshUrl)

  // --- 4. The full-object diff Prisma cannot see --------------------------
  console.log('[drift] normalised pg_dump diff (policies, functions, triggers, grants)')
  const freshDump = normaliseDump(dumpSchema(pgUrlFromContainer(FRESH_PORT)))
  const cloneDump = normaliseDump(readFileSync(join(work, 'legacy-schema.sql'), 'utf8'))
  writeFileSync(join(work, 'fresh.norm.sql'), freshDump, 'utf8')
  writeFileSync(join(work, 'legacy.norm.sql'), cloneDump, 'utf8')

  const freshSet = new Set(freshDump.split('\n'))
  const legacySet = new Set(cloneDump.split('\n'))
  const onlyInLegacy = cloneDump.split('\n').filter((l) => !freshSet.has(l))
  const onlyInFresh = freshDump.split('\n').filter((l) => !legacySet.has(l))

  const policyLines = (lines) => lines.filter((l) => /CREATE POLICY|ROW LEVEL SECURITY|CREATE FUNCTION|CREATE TRIGGER|GRANT |REVOKE /i.test(l))

  // --- 5. The artefact ----------------------------------------------------
  mkdirSync(OUT_DIR, { recursive: true })
  const outPath = join(OUT_DIR, `aws-prod-schema-drift-${stamp}.sql`)

  const header = [
    `-- Schema drift: production today vs prisma/migrations replayed from empty, ${stamp}.`,
    `-- Produced locally by scripts/aws/schema-drift-report.mjs. The production`,
    `-- database was only READ (pg_dump --schema-only); nothing was written to it.`,
    `--`,
    `-- Both throwaway databases run ${TARGET_IMAGE} - the engine the new RDS runs,`,
    `-- not the one production is on today (15). pg_dump 17 reading a 15 server is`,
    `-- the supported direction; the reverse is not.`,
    `--`,
    `-- SECTION 1 is the one that decides the restore: SQL that would turn the`,
    `-- freshly-migrated schema into production's. Every statement here is`,
    `-- something production has that replaying the migrations does NOT produce.`,
    `--`,
    `-- SECTION 2 is the reverse, and is the less dangerous class: something the`,
    `-- migrations produce that production never received.`,
    `--`,
    `-- SECTION 3 is what prisma migrate diff cannot see at all. For this`,
    `-- application that is the important one: RLS policies, FORCE ROW LEVEL`,
    `-- SECURITY, functions, triggers and grants are all created by raw SQL inside`,
    `-- the RLS wave migrations, and a clean SECTION 1 says nothing about them.`,
    `--`,
    `-- EVERY line below needs one sentence of judgement before anything is`,
    `-- applied. Some drift is production having something the migrations should`,
    `-- also produce (fix the migration); some is production carrying something`,
    `-- dead (drop it deliberately); some is an index that only earns its place`,
    `-- under production's data volume.`,
    '',
  ].join('\n')

  const body = [
    '-- ===================================================================',
    '-- SECTION 1 - fresh -> production  (what production has that we do not)',
    '-- ===================================================================',
    freshToLegacy.trim() || '-- (empty: replaying the migrations reproduces production exactly)',
    '',
    '-- ===================================================================',
    '-- SECTION 2 - production -> fresh  (what we have that production lacks)',
    '-- ===================================================================',
    legacyToFresh.trim() || '-- (empty)',
    '',
    '-- ===================================================================',
    '-- SECTION 3 - objects prisma migrate diff does not model',
    '-- ===================================================================',
    `-- Only in PRODUCTION (${onlyInLegacy.length} lines, ${policyLines(onlyInLegacy).length} of them policy/function/trigger/grant):`,
    ...policyLines(onlyInLegacy).map((l) => `--   ${l}`),
    '',
    `-- Only in the FRESH schema (${onlyInFresh.length} lines, ${policyLines(onlyInFresh).length} of them policy/function/trigger/grant):`,
    ...policyLines(onlyInFresh).map((l) => `--   ${l}`),
    '',
    `-- Full normalised dumps for a line-by-line read: ${work}`,
    '',
  ].join('\n')

  writeFileSync(outPath, header + body, 'utf8')

  console.log('')
  console.log(`[drift] wrote ${outPath}`)
  console.log(`[drift] section 1 (production has, we do not): ${freshToLegacy.trim() ? freshToLegacy.trim().split('\n').filter((l) => l.trim() && !l.startsWith('--')).length + ' statements' : 'EMPTY'}`)
  console.log(`[drift] section 2 (we have, production does not): ${legacyToFresh.trim() ? legacyToFresh.trim().split('\n').filter((l) => l.trim() && !l.startsWith('--')).length + ' statements' : 'EMPTY'}`)
  console.log(`[drift] section 3 policy/function/trigger/grant lines: ${policyLines(onlyInLegacy).length} only in production, ${policyLines(onlyInFresh).length} only in fresh`)
  console.log(`[drift] full normalised dumps: ${work}`)
} catch (err) {
  failed = true
  console.error(`[drift] ${String(err?.message ?? err)}`)
} finally {
  if (KEEP) {
    console.log(`[drift] --keep: ${FRESH_NAME} on ${FRESH_PORT}, ${CLONE_NAME} on ${CLONE_PORT} left running`)
  } else {
    removeContainer(FRESH_NAME)
    removeContainer(CLONE_NAME)
  }
  if (!failed) rmSync(work, { recursive: true, force: true })
  else console.error(`[drift] work dir kept for inspection: ${work}`)
}

process.exit(failed ? 1 : 0)
