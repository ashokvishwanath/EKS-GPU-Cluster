output "state_bucket" {
  description = "S3 bucket holding Terraform state for every stack."
  value       = aws_s3_bucket.state.id
}

output "plan_role_arn" {
  description = "Read-only role assumed by pull request plans and drift checks."
  value       = aws_iam_role.github["plan"].arn
}

output "apply_role_arn" {
  description = "Role assumed by deployments from the protected GitHub environment."
  value       = aws_iam_role.github["apply"].arn
}
