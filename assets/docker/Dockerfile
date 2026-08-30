# check=skip=FromPlatformFlagConstDisallowed
#
# ACME application image — one image per environment (NEXT_PUBLIC_* is inlined
# at build time), linux/amd64 for ECS Express Mode on Fargate.
#
# Targets:
#   runtime  (default) Next.js standalone server, non-root, port 3000
#   migrate            Prisma CLI + schema + migrations for `prisma migrate deploy`
#                      (the CLI is a devDependency and not part of the standalone
#                      output, so it gets its own small image)
#
# Build:   docker build --target runtime -t acme:dev .
#          docker build --target migrate -t acme:migrate .
# The base image is pinned by digest (index digest of node:22-bookworm-slim,
# 2026-08-25); bump deliberately, never by tag drift.
#
# Network egress during the build: npm registry (corepack + pnpm), Prisma
# engine downloads (binaries.prisma.sh) and cdn.sheetjs.com — `xlsx` is
# resolved from a tarball URL in the lockfile, not from the registry.

FROM --platform=linux/amd64 node:22-bookworm-slim@sha256:83f487e0a63425e5b4d146fb5e5be574bcbe1b7b843d3ebafdd95eaf7767a7e5 AS base
ENV NEXT_TELEMETRY_DISABLED=1
# openssl: the Prisma engines link against libssl3, which the slim image lacks.
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssl ca-certificates \
 && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# Tooling: pnpm via Corepack (bundled with Node 22; gone from Node 25).
# ---------------------------------------------------------------------------
FROM base AS pnpm
ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    CI=true \
    # `prepare: husky` — exits 0 without a .git directory, but this makes it explicit.
    HUSKY=0 \
    # puppeteer's only consumer is scripts/generate-cost-pdf.js; skip the ~180 MB Chromium.
    PUPPETEER_SKIP_DOWNLOAD=1
RUN corepack enable && corepack prepare pnpm@9.15.4 --activate
WORKDIR /app

# ---------------------------------------------------------------------------
# Dependencies. Layer is keyed on the manifest, the lockfile, the three
# workspace-local ESLint plugins (`link:`/`file:` deps — pnpm resolves them at
# install time, so the directories must exist BEFORE `pnpm install`) and the
# Prisma schema (`postinstall: prisma generate` reads it).
# ---------------------------------------------------------------------------
FROM pnpm AS deps
COPY package.json pnpm-lock.yaml .npmrc ./
COPY prisma/schema.prisma prisma/schema.prisma
COPY eslint-plugin-acme-api eslint-plugin-acme-api
COPY eslint-plugin-acme-design eslint-plugin-acme-design
COPY eslint-plugin-acme-rls eslint-plugin-acme-rls
RUN pnpm install --frozen-lockfile \
 && node -p "require('prisma/package.json').version" > .prisma-cli-version

# ---------------------------------------------------------------------------
# Build. Everything NEXT_PUBLIC_* is a build argument: Next.js inlines it into
# the client bundle, which is why there is one image per environment. The
# marketing-split flags are read by next.config.js at build time as well.
# An argument that is not passed stays unset, so code-level fallbacks apply.
# ---------------------------------------------------------------------------
FROM deps AS build
ARG NEXT_PUBLIC_APP_URL
ARG NEXT_PUBLIC_MARKETING_URL
ARG NEXT_PUBLIC_API_URL
ARG NEXT_PUBLIC_VAPID_PUBLIC_KEY
ARG NEXT_PUBLIC_TURNSTILE_SITE_KEY
ARG NEXT_PUBLIC_IN_APP_TOURS
ARG MARKETING_SPLIT_REDIRECTS
ARG MARKETING_SPLIT_PERMANENT
# Mirrors package.json `build` (8 GB heap). Lower it on a machine with less
# memory: --build-arg NEXT_BUILD_HEAP_MB=6144
ARG NEXT_BUILD_HEAP_MB=8192
COPY . .
# Belt and braces on top of .dockerignore: a .env* file in the context is a
# leaked secret, so the build refuses to continue rather than bake it in.
RUN if ls .env* >/dev/null 2>&1; then \
      echo "refusing to build: .env* file in the build context (check .dockerignore)" >&2; exit 1; \
    fi
# SENTRY_UPLOAD_SOURCEMAPS is deliberately NOT set: source-map upload is an
# explicit opt-in in next.config.js and belongs to a release workflow, not to
# the image build.
RUN node --max-old-space-size=${NEXT_BUILD_HEAP_MB} node_modules/next/dist/bin/next build
# The standalone trace must carry the native artefacts and the shared-state
# modules the server needs at run time. Verified on the first build
# (2026-08-27) — Next traces the Prisma engine through its path.join(__dirname,
# …) annotations and sharp through its optional deps — so no
# outputFileTracingIncludes; this guard turns a future tracing regression into a
# build failure instead of a 500 on the first /_next/image or query.
#
# cache-handler.js + node_modules/ioredis are the same class of assumption and
# get the same treatment. `next.config.js` names cache-handler.js as
# `cacheHandler`, which Next 14.2 adds to the traced server entries
# (build/collect-build-traces.js), and its top-level `require('ioredis')` is
# what pulls ioredis and its six transitive deps into the trace. Nothing else
# does: src/lib/rate-limit-store-valkey.ts loads ioredis through a
# `webpackIgnore` dynamic import, which is invisible to tracing on purpose (it
# must stay out of the Edge middleware bundle). Without this assertion a
# tracing regression would surface as MODULE_NOT_FOUND on the first rate-limit
# check in production.
RUN test -f .next/standalone/server.js  && test -f .next/standalone/cache-handler.js  && test -f .next/standalone/node_modules/ioredis/package.json  && find .next/standalone -name "libquery_engine-debian-openssl-3.0.x.so.node" | grep -q .  && find .next/standalone -name "sharp-linux-x64-*.node" | grep -q .

# ---------------------------------------------------------------------------
# Runtime: the standalone output plus the two directories it does not copy.
# ---------------------------------------------------------------------------
FROM base AS runtime
WORKDIR /app
ENV NODE_ENV=production \
    HOSTNAME=0.0.0.0 \
    PORT=3000
# Owned by node: the image optimizer writes .next/cache/images and the team
# upload route still writes public/uploads (S3 comes with the AWS adapters).
COPY --from=build --chown=node:node /app/.next/standalone ./
COPY --from=build --chown=node:node /app/.next/static ./.next/static
COPY --from=build --chown=node:node /app/public ./public
COPY --chmod=0755 docker/app-entrypoint.sh /usr/local/bin/app-entrypoint
USER node
# The real proof, with production's own module resolution: /app IS the
# standalone root here, so there is no parent node_modules to fall back on the
# way there is in the build stage. Loading cache-handler.js exercises its
# top-level `require('ioredis')` — the same resolution the rate limiter's
# `import('ioredis')` performs on the first admin-login attempt — so a
# half-copied package (the package itself without its transitive deps) fails
# the build here rather than the first rate-limit check in production.
# Both modules only declare classes and constants at load time; nothing
# connects, and no VALKEY_URL is set in the build.
RUN node -e "require('ioredis'); require('/app/cache-handler.js')"
EXPOSE 3000
# The entrypoint composes DATABASE_URL from the PG* pieces when it is not set
# (docker/app-entrypoint.sh) and then execs the command below unchanged.
ENTRYPOINT ["app-entrypoint"]
CMD ["node", "server.js"]

# ---------------------------------------------------------------------------
# Migrate: the Prisma CLI pinned to the exact version the app's lockfile
# resolved, plus schema and migrations. Takes either DATABASE_URL (+
# DATABASE_MIGRATE_URL) or the PG* pieces — the ECS RunTask passes the
# RDS-managed username/password as separate secrets and the entrypoint
# assembles the URL (docker/migrate-entrypoint.sh).
#   docker run --rm -e DATABASE_URL=… -e DATABASE_MIGRATE_URL=… <image>            # migrate deploy
#   docker run --rm -e DATABASE_URL=… -e DATABASE_MIGRATE_URL=… <image> migrate status
#   docker run --rm -e PGHOST=… -e PGUSER=… -e PGPASSWORD=… <image>                # same, RunTask style
# ---------------------------------------------------------------------------
FROM pnpm AS migrate
ENV PRISMA_HIDE_UPDATE_MESSAGE=1
COPY --from=deps /app/.prisma-cli-version ./
RUN node -e "const v = require('fs').readFileSync('.prisma-cli-version', 'utf8').trim(); \
             require('fs').writeFileSync('package.json', JSON.stringify({ name: 'acme-migrate', private: true, dependencies: { prisma: v } }, null, 2))" \
 && pnpm install --prod \
 && rm -f .prisma-cli-version
COPY prisma/schema.prisma prisma/schema.prisma
COPY prisma/migrations prisma/migrations
COPY --chmod=0755 docker/migrate-entrypoint.sh /usr/local/bin/migrate-entrypoint
USER node
ENTRYPOINT ["migrate-entrypoint"]
CMD ["migrate", "deploy"]

# ---------------------------------------------------------------------------
# Dbtools: the repository's own database gates, runnable inside the VPC.
#
# The RDS instance sits in private subnets, so the gates that used to connect
# from a GitHub runner (check-rls-coverage, check-app-role-grants,
# check-migration-preflight) cannot reach it any more. This target carries the
# full dependency tree (they need @prisma/client and scripts/lib), the schema,
# the migrations and the scripts, and execs whatever command it is handed.
#
# Deliberately NOT the migrate image: that one stays a lean Prisma CLI that runs
# on every deploy, while this is a one-off verification tool.
#   docker run --rm -e PGHOST=... -e PGUSER=... -e PGPASSWORD=... <image>
#   docker run --rm ... <image> node scripts/check-app-role-grants.js
# ---------------------------------------------------------------------------
FROM deps AS dbtools
ENV NODE_ENV=production \
    PRISMA_HIDE_UPDATE_MESSAGE=1
# psql, for the one job Prisma cannot do: replaying a pg_dump. A plain dump is
# COPY-format, so it has to go through a real client - and the RDS instance is
# in private subnets, so this task is the only place that can reach it.
# The AWS CLI is deliberately NOT added: @aws-sdk/client-s3 is already a
# production dependency and therefore already in this image, so the download
# costs nothing extra while the CLI would cost ~100 MB.
RUN apt-get update \
 && apt-get install -y --no-install-recommends postgresql-client \
 && rm -rf /var/lib/apt/lists/*
COPY prisma/migrations prisma/migrations
COPY scripts scripts
COPY --chmod=0755 docker/db-entrypoint.sh /usr/local/bin/db-entrypoint
USER node
ENTRYPOINT ["db-entrypoint"]
CMD ["node", "scripts/check-rls-coverage.js"]
