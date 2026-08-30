# ElastiCache Serverless (Valkey) for cross-task coordination.
#
# The reason it exists: every in-memory rate limiter is per-task, so the
# effective cap is `configuredLimit x taskCount`. For adminLoginRateLimiter
# that is a real brute-force weakening, which is why the task count stays at 1
# until this is wired (src/lib/rate-limit-store-valkey.ts).
#
# Wired is not the same as working. AWS documents serverless caches as
# cluster-mode enabled, and the store deliberately uses ioredis' STANDALONE
# client on the reasoning that one endpoint over one virtual shard never emits
# a MOVED/ASK redirect. That reasoning has not been measured against a real
# cache, and a wrong guess degrades the limiter quietly rather than failing an
# apply - so the gate in docs/operations/aws-staging-db-runbook.md
# ("Valkey - the gate") must pass before the task count leaves 1.
#
# It is NOT the only consumer of VALKEY_URL, and the ceilings below must be
# read with that in mind: cache-handler.js (the Next.js incremental cache,
# enabled off Vercel by next.config.js) stores rendered pages and fetch entries
# in the SAME cache. Rate-limit counters are a few thousand short-TTL integers;
# ISR payloads are not. Revisit max_data_storage_gb and max_ecpu_per_second
# against real traffic before this shape is copied into prod.
#
# Serverless rather than a node group: staging is idle most of the week, and a
# node bills whether or not anything talks to it. Serverless bills stored
# GB-hours plus consumed ECPUs, which for a rate-limiter keyspace is close to
# nothing - but "close to nothing" is not a bound, so `cache_usage_limits`
# below is a hard ceiling rather than a comment about expected usage.
#
# TLS is not optional on serverless: there is no plaintext port. That is why
# the endpoint is exported as a `rediss://` URL - the scheme is what turns TLS
# on in ioredis, and a `redis://` URL against this endpoint simply hangs.
#
# It lives in the PRIVATE subnets. Nothing in the cache has any reason to reach
# the internet, and the app tasks reach it over the VPC-local route.

resource "aws_security_group" "valkey" {
  name        = "acme-valkey-${var.environment}"
  description = "ACME Valkey. Accepts 6379 from the app security group only."
  vpc_id      = var.vpc_id

  tags = { Name = "acme-valkey-${var.environment}" }
}

# No egress rule, same as the database security group: a cache initiates
# nothing. No CIDR ingress either - the app security group is the only source,
# which is what makes "who can reach the cache" a membership question rather
# than an address-range question.
#
# 6379 is the primary endpoint. The READER endpoint is a different port (6380)
# and is deliberately not opened - see the comment in outputs.tf for why there
# is no reader_url either. The two go together: opening one without the other
# produces either a dead URL or an unused hole.
resource "aws_vpc_security_group_ingress_rule" "from_app" {
  security_group_id            = aws_security_group.valkey.id
  description                  = "Valkey RESP from ACME tasks"
  ip_protocol                  = "tcp"
  from_port                    = 6379
  to_port                      = 6379
  referenced_security_group_id = var.app_security_group_id
}

resource "aws_elasticache_serverless_cache" "this" {
  engine               = "valkey"
  name                 = "acme-${var.environment}"
  description          = "ACME ${var.environment} - rate-limit coordination across ECS tasks"
  major_engine_version = var.major_engine_version

  subnet_ids         = var.subnet_ids
  security_group_ids = [aws_security_group.valkey.id]

  # The spend ceiling. A runaway key set cannot exceed max_data_storage_gb, and
  # a hot loop cannot exceed max_ecpu_per_second; both are far above what 33
  # rate limiters produce, and both are low enough that a bug is a bounded
  # bill instead of an open one. No minimum is set: the floor should be
  # whatever AWS charges for an idle serverless cache, not a reservation.
  cache_usage_limits {
    data_storage {
      maximum = var.max_data_storage_gb
      unit    = "GB"
    }

    ecpu_per_second {
      maximum = var.max_ecpu_per_second
    }
  }

  tags = { Name = "acme-${var.environment}" }

  # The rule is applied to the security group, not to the cache, so nothing
  # makes it land first. Without this a fresh apply can publish the endpoint
  # (and start the task that reads it) while 6379 is still closed; the store
  # degrades to in-memory and recovers on its own, but "recovers on its own" is
  # a worse property than "was never wrong".
  depends_on = [aws_vpc_security_group_ingress_rule.from_app]
}
