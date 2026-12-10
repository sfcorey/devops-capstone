output "bucket_name" {
  description = "Name of the S3 bucket for Terraform remote state."
  value       = aws_s3_bucket.terraform_state.bucket
}

output "bucket_region" {
  description = "AWS region of the Terraform state bucket."
  value       = data.aws_region.current.region
}
