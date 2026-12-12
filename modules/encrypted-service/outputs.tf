output "bucket_name" {
  description = "Encrypted S3 bucket name"
  value       = aws_s3_bucket.artifacts.bucket
}

output "bucket_arn" {
  description = "Encrypted S3 bucket ARN"
  value       = aws_s3_bucket.artifacts.arn
}

output "log_group_name" {
  description = "CloudWatch log group wired for observability forwarding"
  value       = aws_cloudwatch_log_group.service.name
}

output "ssm_parameter_arn" {
  description = "KMS-encrypted SSM SecureString parameter ARN"
  value       = aws_ssm_parameter.service_metadata.arn
}

output "secret_verification" {
  description = "Non-sensitive SHA-256 prefixes proving Vault and AWS Secrets Manager values resolved"
  value = {
    vault_sha256_prefix = local.vault_secret_fingerprint
    asm_sha256_prefix   = local.asm_secret_fingerprint
  }
}
