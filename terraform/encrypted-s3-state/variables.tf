variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "name_prefix" {
  description = "Unique resource prefix matching Workspace 1 (`tofu_aws_app`)"
  type        = string
  default     = "tofu-demo"
}

variable "environment" {
  description = "Deployment environment"
  type        = string
  default     = "dev"
}

variable "cost_center" {
  description = "Cost center tag (inherited from IaCM Variable Set)"
  type        = string
  default     = "CC-1042"
}

variable "owner" {
  description = "Optional Owner tag for cloud cost attribution"
  type        = string
  default     = ""
}

variable "state_bucket" {
  description = "S3 bucket created by `tofu_aws_app` for BYO encrypted OpenTofu state"
  type        = string
}

variable "state_kms_key_arn" {
  description = "AWS KMS key ARN used by OpenTofu client-side AES-GCM state encryption"
  type        = string
}

variable "remote_state_http_url" {
  description = "Optional Harness IaCM HTTP state URL of `tofu_aws_app` (for `terraform_remote_state` demo)"
  type        = string
  default     = ""
}

variable "observability_endpoint" {
  description = "Observability OTLP endpoint (from IaCM Variable Set)"
  type        = string
  default     = "https://otlp.observability.example.com:4317"
}

variable "observability_api_key" {
  description = "Fetched at runtime from Private HashiCorp Vault via Harness Delegate"
  type        = string
  sensitive   = true
  default     = "local-validation-placeholder"
}

variable "partner_webhook_secret" {
  description = "Fetched at runtime from AWS Secrets Manager via OIDC"
  type        = string
  sensitive   = true
  default     = "local-validation-placeholder"
}
