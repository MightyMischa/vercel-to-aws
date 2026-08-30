#!/usr/bin/env node
/**
 * Gives the `acme_app` database role the credential the application will use.
 *
 * The migrations create the role `NOLOGIN` on purpose — a role that cannot log
 * in cannot be used by anybody, in any environment, until someone deliberately
 * hands it a password. This script is that deliberate step for one environment.
 *
 * It runs INSIDE the VPC as a `dbtools` task, because the database is only
 * reachable from there:
 *   - `DATABASE_URL` (assembled by docker/db-entrypoint.sh from the RDS-managed
 *     master secret) is the connection it uses to run the ALTER ROLE.
 *   - `DATABASE_APP_PASSWORD` is injected from
 *     `acme/<environment>/DATABASE_APP_PASSWORD`, which
 *     scripts/aws/create-app-secrets.mjs generated. The value never appears in
 *     a log line, a task definition or Terraform state.
 *
 * Running it twice is safe: it sets the same password again. Run it whenever
 * DATABASE_APP_PASSWORD is rotated — the secret and the database have to agree,
 * and nothing enforces that automatically.
 *
 * Verification is part of the run, not a separate step: it reconnects AS
 * acme_app and confirms the role can log in, is NOT a superuser, and does NOT
 * bypass RLS. A role that could do either would make every policy in the
 * database decorative.
 */

import { PrismaClient } from '@prisma/client'

const MASTER_URL = process.env.DATABASE_URL
const APP_PASSWORD = process.env.DATABASE_APP_PASSWORD

if (!MASTER_URL) {
  console.error('DATABASE_URL is required (master connection).')
  process.exit(2)
}
if (!APP_PASSWORD) {
  console.error(
    'DATABASE_APP_PASSWORD is required. Inject it from Secrets Manager:\n' +
      '  acme/<environment>/DATABASE_APP_PASSWORD',
  )
  process.exit(2)
}

const master = new PrismaClient({ datasources: { db: { url: MASTER_URL } } })

function appUrl() {
  const u = new URL(MASTER_URL)
  u.username = 'acme_app'
  u.password = APP_PASSWORD
  return u.toString()
}

async function main() {
  const [{ exists }] = await master.$queryRawUnsafe(
    `SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'acme_app') AS exists`,
  )
  if (!exists) {
    console.error('role acme_app does not exist — run the migrations first.')
    process.exit(1)
  }

  // Quoting: the generated password is base64url (letters, digits, - and _),
  // but doubling any quote keeps this correct for a hand-set value too.
  await master.$executeRawUnsafe(
    `ALTER ROLE acme_app WITH LOGIN PASSWORD '${APP_PASSWORD.replace(/'/g, "''")}'`,
  )
  console.log('acme_app: LOGIN granted, password set from Secrets Manager')

  const app = new PrismaClient({ datasources: { db: { url: appUrl() } } })
  try {
    const [row] = await app.$queryRawUnsafe(
      `SELECT current_user AS "user", rolsuper AS super, rolbypassrls AS bypassrls
       FROM pg_roles WHERE rolname = current_user`,
    )
    console.log(`connected as ${row.user} — superuser: ${row.super}, bypassrls: ${row.bypassrls}`)
    if (row.user !== 'acme_app' || row.super || row.bypassrls) {
      console.error('refusing to call this done: the app role must be an ordinary, RLS-bound role.')
      process.exit(1)
    }
    console.log('OK: acme_app can log in and is subject to row-level security.')
  } finally {
    await app.$disconnect()
  }
}

main()
  .catch((err) => {
    console.error('bootstrap failed:', String(err?.message ?? err))
    process.exit(1)
  })
  .finally(() => master.$disconnect())
