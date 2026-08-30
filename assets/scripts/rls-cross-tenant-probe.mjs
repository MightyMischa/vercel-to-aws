#!/usr/bin/env node
/**
 * Cross-tenant probe for a fresh AWS environment — the §11.2 phase-3 criterion
 * "RLS scharf und eine Cross-Tenant-Query liefert 0 Zeilen", proven against the
 * real database instead of asserted.
 *
 * It runs INSIDE the VPC as an ECS task (the `dbtools` image), because that is
 * the only place the RDS instance is reachable from.
 *
 * What it does, in one run:
 *   1. Read `rolcanlogin` for `acme_app`, then give it a LOGIN and a password.
 *      The cleanup restores exactly the state that was observed, and only if the
 *      ALTER actually happened. A role that ALREADY has LOGIN belongs to a live
 *      environment and its password is in use, so the probe refuses to run
 *      without DATABASE_APP_PASSWORD rather than overwriting it with a
 *      throwaway.
 *   2. Seed two clubs, A and B, each with one athlete. Ids are prefixed
 *      `rlsprobe-` so the cleanup can be exact.
 *   3. Reconnect AS acme_app — the role the application uses, the one RLS
 *      actually applies to (the master is rds_superuser and would bypass it) —
 *      and ask three questions inside a transaction that sets app.club_id to A:
 *        - do I see A's athlete?            expected: yes
 *        - do I see B's athlete?            expected: NO ROWS  ← the criterion
 *        - can I write a row into club B?   expected: refused by WITH CHECK
 *   4. Clean up: delete the probe rows and take LOGIN away from acme_app.
 *      Cleanup runs in `finally`, so a failed assertion still leaves the
 *      database as it was found.
 *
 * Exit code 0 only if every expectation held. Any other outcome is a finding.
 *
 * Usage (inside the task): node scripts/aws/rls-cross-tenant-probe.mjs
 * Env: DATABASE_URL (master connection; docker/db-entrypoint.sh assembles it).
 *      DATABASE_APP_PASSWORD (optional, but MANDATORY on any environment whose
 *      service is already running: without it the cleanup revokes acme_app's
 *      login). The dbtools task definition already injects it.
 */

import { PrismaClient } from '@prisma/client'
import { randomBytes } from 'node:crypto'

const MASTER_URL = process.env.DATABASE_URL
if (!MASTER_URL) {
  console.error('DATABASE_URL is required (master connection).')
  process.exit(2)
}

const CLUB_A = 'rlsprobe-club-a'
const CLUB_B = 'rlsprobe-club-b'
const ATHLETE_A = 'rlsprobe-athlete-a'
const ATHLETE_B = 'rlsprobe-athlete-b'
const TEAM_A = 'rlsprobe-team-a'
const TEAM_B = 'rlsprobe-team-b'
const SPORT = 'rlsprobe-sport'

// The credential the probe connects with, and the state it has to put back.
//
// The cleanup used to end with `ALTER ROLE acme_app WITH NOLOGIN PASSWORD
// NULL`, unconditionally. That is correct on a fresh environment, where the role
// never had a credential, and destructive on a live one: it discards the
// password the running web tasks authenticate with. Secrets Manager keeps a
// valid-looking value, Terraform reports nothing, and the only symptom is failed
// database connections in the task logs.
//
// The fix is to OBSERVE the role's state rather than infer it from which
// environment variables happen to be set. Before anything is altered the probe
// reads `rolcanlogin`, and the cleanup restores exactly that - and only if the
// probe actually got as far as changing it.
const REAL_APP_PASSWORD = process.env.DATABASE_APP_PASSWORD || ''
const APP_PASSWORD = REAL_APP_PASSWORD || randomBytes(24).toString('base64url')

// Set once the ALTER has actually succeeded. A failure BEFORE that point must
// leave the role untouched - restoring in that case would change a role the
// probe never modified.
let roleWasAltered = false
let originalCanLogin = null

function appUrl() {
  const u = new URL(MASTER_URL)
  u.username = 'acme_app'
  u.password = APP_PASSWORD
  return u.toString()
}

const master = new PrismaClient({ datasources: { db: { url: MASTER_URL } } })

const results = []
function check(name, ok, detail) {
  results.push({ name, ok, detail })
  console.log(`${ok ? 'OK  ' : 'FAIL'}  ${name}${detail ? ` — ${detail}` : ''}`)
}

async function seed() {
  // Club.sportId is a required FK and Sport is seeded by db:seed, not by the
  // migrations — on a fresh environment the probe has to bring its own.
  await master.$executeRawUnsafe(
    `INSERT INTO "Sport" (id, type, name, positions, metrics, "periodStructure",
                          "matchDuration", "rosterSizeMin", "rosterSizeMax",
                          "trainingFocusAreas", "aiPromptConfig", "updatedAt")
     SELECT $1, 'FOOTBALL', 'RLS probe', '[]'::jsonb, '[]'::jsonb, '{}'::jsonb,
            90, 11, 22, '[]'::jsonb, '{}'::jsonb, now()
     WHERE NOT EXISTS (SELECT 1 FROM "Sport" WHERE id = $1)`,
    SPORT,
  );

  // The master is rds_superuser, so these writes are not subject to RLS.
  await master.$executeRawUnsafe(
    `INSERT INTO "Club" (id, name, slug, "sportId", "updatedAt")
     VALUES ($1, 'RLS probe A', $3, $5, now()), ($2, 'RLS probe B', $4, $5, now())
     ON CONFLICT (id) DO NOTHING`,
    CLUB_A,
    CLUB_B,
    'rlsprobe-a',
    'rlsprobe-b',
    SPORT,
  )
  await master.$executeRawUnsafe(
    `INSERT INTO "Team" (id, name, "ageGroup", season, "clubId", "updatedAt")
     VALUES ($1, 'Probe A', 'U19', '2026/2027', $3, now()), ($2, 'Probe B', 'U19', '2026/2027', $4, now())
     ON CONFLICT (id) DO NOTHING`,
    TEAM_A,
    TEAM_B,
    CLUB_A,
    CLUB_B,
  )
  await master.$executeRawUnsafe(
    `INSERT INTO "Athlete" (id, "firstName", "lastName", position, "positionCategory", "clubId", "currentTeamId", "updatedAt")
     VALUES ($1, 'Probe', 'AthleteA', 'MIDFIELD', 'MIDFIELD'::"PositionCategory", $3, $5, now()),
            ($2, 'Probe', 'AthleteB', 'MIDFIELD', 'MIDFIELD'::"PositionCategory", $4, $6, now())
     ON CONFLICT (id) DO NOTHING`,
    ATHLETE_A,
    ATHLETE_B,
    CLUB_A,
    CLUB_B,
    TEAM_A,
    TEAM_B,
  )
}

async function probeAsApp() {
  const app = new PrismaClient({ datasources: { db: { url: appUrl() } } })
  try {
    // One transaction, one pinned connection: set_config(..., true) is
    // transaction-local, exactly how src/lib/prisma-rls.ts injects it.
    await app.$transaction(async (tx) => {
      await tx.$executeRawUnsafe(`SELECT set_config('app.club_id', $1, true)`, CLUB_A)

      const own = await tx.$queryRawUnsafe(
        `SELECT id FROM "Athlete" WHERE id = $1`,
        ATHLETE_A,
      )
      check('own club row is visible', own.length === 1, `${own.length} row(s)`)

      const foreign = await tx.$queryRawUnsafe(
        `SELECT id FROM "Athlete" WHERE id = $1`,
        ATHLETE_B,
      )
      check('cross-tenant row returns 0 rows', foreign.length === 0, `${foreign.length} row(s)`)

      const all = await tx.$queryRawUnsafe(
        `SELECT "clubId", count(*)::int AS n FROM "Athlete" GROUP BY "clubId"`,
      )
      const leaked = all.filter((r) => r.clubId !== CLUB_A)
      check(
        'no other tenant is reachable at all',
        leaked.length === 0,
        leaked.length ? `visible clubIds: ${leaked.map((r) => r.clubId).join(', ')}` : 'only own club',
      )
    })

    // WITH CHECK: writing into the other tenant must be refused even though
    // the row would be invisible afterwards.
    let refused = false
    let message = ''
    try {
      await app.$transaction(async (tx) => {
        await tx.$executeRawUnsafe(`SELECT set_config('app.club_id', $1, true)`, CLUB_A)
        await tx.$executeRawUnsafe(
          `INSERT INTO "Athlete" (id, "firstName", "lastName", position, "positionCategory", "clubId", "currentTeamId", "updatedAt")
           VALUES ('rlsprobe-athlete-x', 'Probe', 'Injected', 'MIDFIELD', 'MIDFIELD'::"PositionCategory", $1, $2, now())`,
          CLUB_B,
          TEAM_B,
        )
      })
    } catch (err) {
      refused = true
      message = String(err?.message ?? err).split('\n').find((l) => l.includes('policy')) ?? 'refused'
    }
    check('write into another tenant is refused', refused, message)
  } finally {
    await app.$disconnect()
  }
}

async function main() {
  try {
    // Observe first. `rolcanlogin` is the only thing that distinguishes a fresh
    // environment (NOLOGIN, no credential to lose) from a live one.
    const rows = await master.$queryRawUnsafe(
      `SELECT rolcanlogin FROM pg_roles WHERE rolname = 'acme_app'`,
    )
    if (rows.length === 0) {
      console.error('acme_app does not exist - run the migrations first.')
      process.exit(1)
    }
    originalCanLogin = rows[0].rolcanlogin === true

    // A role that can already log in has a password this probe does not know,
    // and overwriting it with a throwaway would take the service down. Refuse
    // rather than guess: either the real credential is supplied, or nothing is
    // touched.
    if (originalCanLogin && !REAL_APP_PASSWORD) {
      console.error('acme_app already has LOGIN, so this environment is live and its password')
      console.error('is in use. Set DATABASE_APP_PASSWORD to the real value (the dbtools task')
      console.error('definition injects it) so the probe can borrow it and put it back.')
      process.exit(2)
    }

    await master.$executeRawUnsafe(
      `ALTER ROLE acme_app WITH LOGIN PASSWORD '${APP_PASSWORD.replace(/'/g, "''")}'`,
    )
    roleWasAltered = true
    await seed()
    await probeAsApp()
  } finally {
    // Exact cleanup, in reverse order. Runs even when an expectation failed.
    try {
      await master.$executeRawUnsafe(`DELETE FROM "Athlete" WHERE id LIKE 'rlsprobe-%'`)
      await master.$executeRawUnsafe(`DELETE FROM "Team" WHERE id LIKE 'rlsprobe-%'`)
      await master.$executeRawUnsafe(`DELETE FROM "Club" WHERE id LIKE 'rlsprobe-%'`)
      await master.$executeRawUnsafe(`DELETE FROM "Sport" WHERE id LIKE 'rlsprobe-%'`)
      if (!roleWasAltered) {
        // The probe never got as far as changing the role, so there is nothing
        // to restore and touching it here would be the bug this guards against.
        console.log('cleanup: probe rows removed, acme_app was never altered')
      } else if (originalCanLogin) {
        // Restated rather than left alone, so a probe that failed halfway still
        // leaves the role exactly as the service needs it.
        await master.$executeRawUnsafe(
          `ALTER ROLE acme_app WITH LOGIN PASSWORD '${REAL_APP_PASSWORD.replace(/'/g, "''")}'`,
        )
        console.log('cleanup: probe rows removed, acme_app restored to LOGIN with its real credential')
      } else {
        await master.$executeRawUnsafe(`ALTER ROLE acme_app WITH NOLOGIN PASSWORD NULL`)
        console.log('cleanup: probe rows removed, acme_app back to NOLOGIN as it was found')
      }
    } catch (err) {
      console.error('cleanup failed — inspect manually:', String(err?.message ?? err))
    }
    await master.$disconnect()
  }

  const failed = results.filter((r) => !r.ok)
  console.log(`\n${results.length - failed.length}/${results.length} expectations held`)
  if (failed.length > 0) process.exit(1)
  console.log('RLS is enforcing for acme_app: cross-tenant reads and writes are both denied.')
}

main().catch((err) => {
  console.error('probe aborted:', String(err?.stack ?? err))
  process.exit(2)
})
