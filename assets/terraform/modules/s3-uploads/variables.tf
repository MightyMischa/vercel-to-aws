variable "environment" {
  description = "ACME environment (staging | prod); scopes the bucket and role names."
  type        = string
}

variable "cloudfront_distribution_arn" {
  description = "ARN of the one distribution allowed to read the bucket. Required, and deliberately not derived here: the distribution needs the bucket's domain name, so passing the ARN back in is what keeps the graph acyclic."
  type        = string
}

# REQUIRED, with no default on purpose - see the same variable in
# modules/cloudfront/variables.tf. The env root is the single declaration site;
# a default here would silently disagree with it the day it changes.
variable "public_prefix" {
  description = "Key prefix the app writes under and CloudFront serves, with no leading or trailing slash. Declared once in the env root and passed to this module and modules/cloudfront; must equal PUBLIC_PREFIX in src/lib/storage/object-store.ts."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.public_prefix))
    error_message = "public_prefix must be a single lowercase path segment without slashes."
  }
}

variable "noncurrent_version_retention_days" {
  description = "How long a superseded object version stays recoverable. Long enough to notice a bad deploy, short enough that versioning cannot grow the bill without bound."
  type        = number
  default     = 30

  validation {
    condition     = var.noncurrent_version_retention_days >= 1
    error_message = "noncurrent_version_retention_days must be at least 1."
  }
}
