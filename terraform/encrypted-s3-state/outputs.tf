output "lambda_function_name" {
  description = "Provisioned AWS Lambda dispatcher name"
  value       = aws_lambda_function.dispatcher.function_name
}

output "lambda_function_arn" {
  description = "Provisioned AWS Lambda ARN (consumable by downstream Harness CD stages)"
  value       = aws_lambda_function.dispatcher.arn
}

output "upstream_events_table" {
  description = "DynamoDB table name resolved from Workspace 1 (`tofu_aws_app`)"
  value       = local.foundation.events_table_name
}

output "state_encryption_kms_key" {
  description = "AWS KMS key encrypting this workspace's OpenTofu state client-side"
  value       = local.kms_key_arn
}
