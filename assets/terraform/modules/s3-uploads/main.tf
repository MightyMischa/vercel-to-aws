# Private S3 bucket for user uploads, plus the ECS TASK role that writes to it.
#
# Uploaded bytes must not land on the task filesystem: on Fargate it does not
# survive the task, and with two tasks behind one load balancer the second one
# cannot serve what the first one wrote (src/lib/storage/object-store.ts).
#
# The bucket is never public. Reads happen through CloudFront only, over an
# Origin Access Control: CloudFront signs each origin request with SigV4 and
# the bucket policy accepts exactly one distribution ARN. That is why
# `cloudfront_distribution_arn` is a variable rather than something this module
# derives - the distribution needs the bucket's domain name and the bucket
# policy needs the distribution's ARN, and splitting them across two resources
# is what keeps the graph acyclic (bucket -> distribution -> bucket policy).
#
# The role here is the TASK role, not the task EXECUTION role. The execution
# role is the ECS agent's identity (pull the image, write logs, inject secrets)
# and lives in the platform layer because it must survive an env destroy. The
# task role is the identity of the application PROCESS, its only permission is
# writing into this bucket, and it therefore belongs next to the bucket: when
# `terraform destroy` takes the env layer, both go together.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

resource "aws_s3_bucket" "uploads" {
  # Bucket names are globally unique; the account id is the same disambiguator
  # the state buckets use (terraform/README.md).
  bucket = "acme-uploads-${var.environment}-${data.aws_caller_identity.current.account_id}"

  tags = { Name = "acme-uploads-${var.environment}" }
}

resource "aws_s3_bucket_public_access_block" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ACLs off entirely. The upload path never sends one, CloudFront reads through
# the bucket policy, and with BucketOwnerEnforced a future `ACL: public-read`
# is refused by S3 instead of quietly publishing an athlete photo.
resource "aws_s3_bucket_ownership_controls" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# SSE-S3 (AES256), not SSE-KMS. The content is club media - logos, athlete and
# evidence photos - with no regulatory requirement for a customer-managed key,
# and SSE-KMS would add a KMS request charge to every cache miss CloudFront
# forwards plus a key-policy grant for the CloudFront service principal, i.e. a
# second way for /uploads/* to start answering 403. Switching later is this
# block plus that grant; objects already written stay readable either way.
resource "aws_s3_bucket_server_side_encryption_configuration" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Versioning ON. Keys carry a timestamp and are effectively immutable, so
# versions are not a write amplifier in normal operation; what they buy is
# recovery from the two failures that actually happen - a bad key derivation
# overwriting a live object, and a delete run against the wrong prefix. The
# lifecycle rule below is what keeps "on" from meaning "unbounded".
resource "aws_s3_bucket_versioning" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  # Noncurrent versions are a recovery window, not an archive.
  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = var.noncurrent_version_retention_days
    }
  }

  # A multipart upload that never completes is invisible in the object listing
  # and billed forever. Nothing uploads multipart today; the rule costs nothing
  # and closes the hole before something does.
  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.uploads]
}

# --- Bucket policy -----------------------------------------------------------

data "aws_iam_policy_document" "uploads" {
  # Plaintext is refused for everyone, the task role included. S3 endpoints
  # accept HTTP by default; this statement is the only thing that says no.
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [
      aws_s3_bucket.uploads.arn,
      "${aws_s3_bucket.uploads.arn}/*",
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # Read is CloudFront's, and only for the prefix the distribution routes.
  # AWS:SourceArn is what makes this ONE distribution instead of any
  # CloudFront distribution in any AWS account.
  statement {
    sid     = "AllowCloudFrontReadUploads"
    effect  = "Allow"
    actions = ["s3:GetObject"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    resources = ["${aws_s3_bucket.uploads.arn}/${var.public_prefix}/*"]

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [var.cloudfront_distribution_arn]
    }
  }
}

resource "aws_s3_bucket_policy" "uploads" {
  bucket = aws_s3_bucket.uploads.id
  policy = data.aws_iam_policy_document.uploads.json

  # A policy applied before the block reaches the bucket can be refused as
  # "public"; ordering it explicitly removes the race.
  depends_on = [aws_s3_bucket_public_access_block.uploads]
}

# --- ECS task role -----------------------------------------------------------

# The trust policy names a SERVICE, so without a condition it says "any ECS
# task, in any AWS account, may become this role" - the confused-deputy shape:
# ecs-tasks.amazonaws.com is the deputy, and someone else's task definition in
# someone else's account is the confusing party. The two condition keys ECS
# populates when it assumes a task role close it (the pattern AWS documents for
# taskRoleArn): SourceAccount pins the caller to this account, SourceArn pins
# it to an ECS resource in this account and Region. ArnLike rather than
# StringEquals because the concrete ARN is a task id that does not exist yet,
# and the cluster is deliberately left out of the pattern - it lives in the env
# root and passing it in would make the bucket depend on the cluster.
data "aws_iam_policy_document" "task_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:ecs:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:*"]
    }
  }
}

resource "aws_iam_role" "task" {
  name               = "acme-ecs-task-${var.environment}"
  description        = "Identity of the ACME application process. Writes user uploads into the ${var.environment} uploads bucket; nothing else."
  assume_role_policy = data.aws_iam_policy_document.task_trust.json
}

# Exactly what src/lib/storage/object-store.ts calls: PutObjectCommand under
# the public_prefix. No GetObject (reads go through CloudFront), no
# DeleteObject (nothing deletes today - add it with the code that needs it),
# no ListBucket (keys are derived, never discovered), no kms:* (AES256).
data "aws_iam_policy_document" "task_write_uploads" {
  statement {
    sid       = "WriteUploads"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.uploads.arn}/${var.public_prefix}/*"]
  }
}

resource "aws_iam_role_policy" "task_write_uploads" {
  name   = "write-uploads-${var.environment}"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task_write_uploads.json
}
