variable "service_name" {
  description = "Short service identifier (e.g., billing-events)"
  type        = string
}

variable "environment" {
  description = "Deployment environment (dev, staging, prod)"
  type        = string
}

variable "kms_key_arn" {
  description = "Customer-managed AWS KMS key ARN used to encrypt S3, CloudWatch Logs, and SSM"
  type        = string
}

variable "observability_endpoint" {
  description = "Enterprise observability OTLP ingest URL"
  type        = string
  default     = "https://otlp.observability.example.com:4317"
}

variable "observability_api_key" {
  description = "Injected at runtime from Private HashiCorp Vault via Harness IaCM Variable Set"
  type        = string
  sensitive   = true
}

variable "partner_webhook_secret" {
  description = "Injected at runtime from AWS Secrets Manager via Harness IaCM Variable Set"
  type        = string
  sensitive   = true
}

variable "log_retention_days" {
  description = "CloudWatch log retention window in days"
  type        = number
  default     = 14
}

variable "tags" {
  description = "Additional resource tags"
  type        = map(string)
  default     = {}
}
