#!/bin/sh
# Entrypoint of the `migrate` image target (Dockerfile).
#
# Two ways to hand it a database:
#   1. DATABASE_URL (+ DATABASE_MIGRATE_URL) — as before; used by the CI check
#      against the postgres:17 service container and by local runs.
#   2. PGHOST / PGUSER / PGPASSWORD [/ PGPORT / PGDATABASE / PGSSLMODE] — the
#      ECS RunTask path. RDS rotates the master password itself and hands the
#      task username and password as separate Secrets Manager JSON keys, so
#      the URL has to be assembled here, at start, from the live values. A
#      pre-composed connection-string secret would go stale on the first
#      rotation.
#
# The URL is never printed. Everything after the entrypoint is passed to the
# Prisma CLI unchanged (`migrate deploy` by default, see CMD).
set -eu

if [ -z "${DATABASE_URL:-}" ] && [ -n "${PGHOST:-}" ]; then
  : "${PGUSER:?PGUSER is required when PGHOST is set}"
  : "${PGPASSWORD:?PGPASSWORD is required when PGHOST is set}"
  # Percent-encode the password: RDS-generated passwords avoid / @ " and
  # space, but a URL must not depend on that.
  encoded_password=$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$PGPASSWORD")
  DATABASE_URL="postgresql://${PGUSER}:${encoded_password}@${PGHOST}:${PGPORT:-5432}/${PGDATABASE:-acme}?sslmode=${PGSSLMODE:-require}"
  export DATABASE_URL
  unset encoded_password
fi

# directUrl in schema.prisma; migrations must not go through a pooler.
export DATABASE_MIGRATE_URL="${DATABASE_MIGRATE_URL:-${DATABASE_URL:-}}"

exec node_modules/.bin/prisma "$@"
