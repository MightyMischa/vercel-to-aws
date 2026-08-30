#!/bin/sh
# Entrypoint of the `dbtools` image target (Dockerfile).
#
# Same URL assembly as docker/migrate-entrypoint.sh — the ECS task receives the
# RDS-managed username and password as two separate Secrets Manager keys, so the
# connection string has to be built at start rather than stored — but instead of
# execing the Prisma CLI it execs whatever command it is given. That is what
# lets the repository's own database gates (scripts/check-rls-coverage.js,
# check-app-role-grants.js, check-migration-preflight.js) run INSIDE the VPC,
# which is the only place the database is reachable from.
#
# The URL is never printed.
set -eu

if [ -z "${DATABASE_URL:-}" ] && [ -n "${PGHOST:-}" ]; then
  : "${PGUSER:?PGUSER is required when PGHOST is set}"
  : "${PGPASSWORD:?PGPASSWORD is required when PGHOST is set}"
  encoded_password=$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$PGPASSWORD")
  DATABASE_URL="postgresql://${PGUSER}:${encoded_password}@${PGHOST}:${PGPORT:-5432}/${PGDATABASE:-acme}?sslmode=${PGSSLMODE:-require}"
  export DATABASE_URL
  unset encoded_password
fi

# The gate scripts read DATABASE_URL; migration-preflight also consults directUrl.
export DATABASE_MIGRATE_URL="${DATABASE_MIGRATE_URL:-${DATABASE_URL:-}}"

exec "$@"
