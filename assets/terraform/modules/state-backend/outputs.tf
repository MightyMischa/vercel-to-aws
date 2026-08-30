output "bucket" {
  description = "Name of the state bucket."
  value       = aws_s3_bucket.state.bucket
}

output "kms_key_arn" {
  description = "ARN of the CMK encrypting the state — pass as backend kms_key_id."
  value       = aws_kms_key.state.arn
}

output "region" {
  value = data.aws_region.current.region
}
