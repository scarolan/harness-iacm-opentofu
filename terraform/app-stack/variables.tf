variable "aws_region" {
  description = "AWS region for demo resources"
  type        = string
  default     = "us-east-1"
}

variable "name_prefix" {
  description = "Unique resource prefix for this demo stand-up"
  type        = string
  default     = "tofu-demo"
}

variable "environment" {
  description = "Deployment environment tag"
  type        = string
  default     = "dev"
}

variable "release_label" {
  description = "Fast-change label updated during the <45s live OpenTofu execution"
  type        = string
  default     = "2026.12.1"
}

variable "cost_center" {
  description = "Cost center tag (populated from shared IaCM Variable Set, enforced by OPA)"
  type        = string
  default     = "CC-1042"
}

variable "owner" {
  description = "Optional Owner tag for cloud cost attribution"
  type        = string
  default     = ""
}

variable "dynamodb_billing_mode" {
  description = "PAY_PER_REQUEST ($0 idle) — switch to PROVISIONED to trigger a +$330/mo Infracost spike & OPA block"
  type        = string
  default     = "PAY_PER_REQUEST"
}

variable "dynamodb_read_capacity" {
  description = "Provisioned RCU (used only when dynamodb_billing_mode = PROVISIONED)"
  type        = number
  default     = 500
}

variable "dynamodb_write_capacity" {
  description = "Provisioned WCU (used only when dynamodb_billing_mode = PROVISIONED)"
  type        = number
  default     = 500
}

variable "lambda_memory_mb" {
  description = "Serverless ingestor memory in MB (capped at 1024 MB in non-prod by OPA)"
  type        = number
  default     = 256
}

variable "enable_kms_encryption" {
  description = "Encrypt DynamoDB with customer-managed KMS — set false to trigger the Sentinel-to-OPA encryption block"
  type        = bool
  default     = true
}

variable "observability_endpoint" {
  description = "Observability OTLP endpoint (from IaCM Variable Set)"
  type        = string
  default     = "https://otlp.observability.example.com:4317"
}

variable "observability_api_key" {
  description = "Secret fetched at runtime from Private HashiCorp Vault via Harness Delegate"
  type        = string
  sensitive   = true
  default     = "local-validation-placeholder"
}

variable "partner_webhook_secret" {
  description = "Secret fetched at runtime from AWS Secrets Manager via OIDC"
  type        = string
  sensitive   = true
  default     = "local-validation-placeholder"
}
