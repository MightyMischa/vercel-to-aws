#!/bin/sh
# Entrypoint of the `runtime` image target (Dockerfile).
#
# Composes DATABASE_URL from the PG* pieces when it is not already set, for the
# same reason docker/migrate-entrypoint.sh does: the password lives in Secrets
# Manager and is rotated there, so a pre-composed connection-string secret would
# go stale and strand the service. Set DATABASE_URL directly and this is a no-op
# — which is what Vercel, `next dev` and every local run do.
#
# The application connects as `acme_app`, the role row-level security applies
# to. It must never be handed the master credential: the master is
# rds_superuser and would bypass every policy in the database.
#
# The URL is never printed.
set -eu

if [ -z "${DATABASE_URL:-}" ] && [ -n "${PGHOST:-}" ]; then
  : "${PGUSER:?PGUSER is required when PGHOST is set}"
  : "${PGPASSWORD:?PGPASSWORD is required when PGHOST is set}"

  encoded_password=$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$PGPASSWORD")

  # The query string is the deployment baseline documented in .env.example:
  #   sslmode=require      the instance sets rds.force_ssl, so this is mandatory
  #   statement_timeout    caps a runaway query at the Postgres level (10 s)
  #   connection_limit     bounds one process's pool; there is no pooler in front
  #   pool_timeout         fail fast instead of queueing forever
  params="sslmode=${PGSSLMODE:-require}&connection_limit=${PG_CONNECTION_LIMIT:-10}&pool_timeout=${PG_POOL_TIMEOUT:-15}&statement_timeout=${PG_STATEMENT_TIMEOUT:-10000}"
  DATABASE_URL="postgresql://${PGUSER}:${encoded_password}@${PGHOST}:${PGPORT:-5432}/${PGDATABASE:-acme}?${params}"
  export DATABASE_URL
  unset encoded_password
fi

# schema.prisma declares directUrl; nothing in the request path uses it, but
# Prisma validates the datasource block at startup and refuses to load without
# it. Same connection — there is no pooler to bypass.
export DATABASE_MIGRATE_URL="${DATABASE_MIGRATE_URL:-${DATABASE_URL:-}}"

exec "$@"
