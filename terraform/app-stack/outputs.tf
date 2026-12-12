output "ingestor_lambda_arn" {
  description = "Serverless event ingestor Lambda ARN (used by trigger-drift.sh and downstream CD)"
  value       = aws_lambda_function.ingestor.arn
}

output "events_table_name" {
  description = "DynamoDB serverless events table name"
  value       = aws_dynamodb_table.events.name
}

output "kms_key_arn" {
  description = "Customer-managed KMS key ARN"
  value       = aws_kms_key.workload.arn
}

output "byo_state_bucket" {
  description = "S3 bucket name for Workspace 2's client-side KMS encrypted OpenTofu state"
  value       = aws_s3_bucket.byo_state.bucket
}

output "service_artifacts_bucket" {
  description = "Enterprise module KMS-encrypted artifacts bucket"
  value       = module.core_service.bucket_name
}

output "secret_verification" {
  description = "Confirms runtime resolution of Private Vault and AWS Secrets Manager values"
  value       = module.core_service.secret_verification
}
