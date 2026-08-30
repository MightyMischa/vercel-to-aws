output "bucket_name" {
  description = "Value for the app's UPLOADS_BUCKET. While it is unset each caller keeps its pre-migration fallback (local disk / Vercel Blob)."
  value       = aws_s3_bucket.uploads.id
}

output "bucket_arn" {
  value = aws_s3_bucket.uploads.arn
}

output "bucket_regional_domain_name" {
  description = "Origin domain for CloudFront. The REGIONAL name, not the global one: the global name answers a redirect for the first requests after bucket creation, and CloudFront would cache it."
  value       = aws_s3_bucket.uploads.bucket_regional_domain_name
}

output "task_role_arn" {
  description = "Task role for the ECS service - the identity of the application process, distinct from the task execution role."
  value       = aws_iam_role.task.arn
}

output "task_role_name" {
  description = "For attaching further inline policies from the env layer, next to whatever grants them."
  value       = aws_iam_role.task.name
}
