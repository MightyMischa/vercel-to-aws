output "url" {
  description = "Value for the app's VALKEY_URL. The rediss:// scheme is load-bearing: ElastiCache Serverless has no plaintext port, and ioredis only negotiates TLS when the scheme says so."
  value       = "rediss://${one(aws_elasticache_serverless_cache.this.endpoint).address}:${one(aws_elasticache_serverless_cache.this.endpoint).port}"
}

output "endpoint_address" {
  description = "Hostname alone, for a psql-style probe or a security-group sanity check."
  value       = one(aws_elasticache_serverless_cache.this.endpoint).address
}

# There is deliberately NO `reader_url` output.
#
# ElastiCache Serverless publishes the reader endpoint on port 6380, and the
# security group above admits 6379 only - so a reader URL would be a value that
# looks usable and is not: anything opening a read-from-replica connection
# would hang until its connect budget expired, which in the rate-limit store
# reads as "Valkey is slow" rather than as "that port is closed".
#
# Closed rather than opened, because nothing wants it. The rate-limit store
# does read-modify-write inside one EVAL, which must hit the primary, and the
# other consumer of VALKEY_URL - cache-handler.js, the Next.js incremental
# cache - writes as well. Adding a reader would mean a second ingress rule for
# a capability no caller has.
#
# A future read-only consumer therefore needs BOTH halves: an ingress rule for
# 6380 in main.tf AND the output. Adding only the output brings back exactly
# the dead value this comment exists to explain.

output "security_group_id" {
  value = aws_security_group.valkey.id
}

output "arn" {
  value = aws_elasticache_serverless_cache.this.arn
}
