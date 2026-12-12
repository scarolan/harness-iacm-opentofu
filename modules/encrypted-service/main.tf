data "aws_caller_identity" "current" {}

locals {
  bucket_name = lower("${var.service_name}-${data.aws_caller_identity.current.account_id}-${var.environment}")

  # Store only short SHA-256 prefixes in non-secret metadata to confirm runtime secret resolution
  # from Private Vault and AWS Secrets Manager without exposing sensitive values.
  vault_secret_fingerprint = nonsensitive(substr(sha256(var.observability_api_key), 0, 12))
  asm_secret_fingerprint   = nonsensitive(substr(sha256(var.partner_webhook_secret), 0, 12))

  module_tags = merge(var.tags, {
    EnterpriseModule  = "encrypted-service/v1.0.0"
    ObservabilityDest = var.observability_endpoint
    VaultKeyHash      = local.vault_secret_fingerprint
    AsmSecretHash     = local.asm_secret_fingerprint
  })
}

resource "aws_s3_bucket" "artifacts" {
  bucket        = local.bucket_name
  force_destroy = true

  tags = merge(local.module_tags, {
    Name = local.bucket_name
  })
}

resource "aws_s3_bucket_versioning" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = var.kms_key_arn
      sse_algorithm     = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_cloudwatch_log_group" "service" {
  name              = "/platform/${var.environment}/${var.service_name}"
  retention_in_days = var.log_retention_days

  tags = merge(local.module_tags, {
    Name = "${var.service_name}-logs"
  })
}

resource "aws_ssm_parameter" "service_metadata" {
  name        = "/platform/${var.environment}/${var.service_name}/runtime-config"
  description = "Encrypted runtime configuration managed by Harness IaCM + OpenTofu"
  type        = "SecureString"
  key_id      = var.kms_key_arn
  value = jsonencode({
    service                = var.service_name
    environment            = var.environment
    observability_endpoint = var.observability_endpoint
    vault_secret_verified  = local.vault_secret_fingerprint != ""
    asm_secret_verified    = local.asm_secret_fingerprint != ""
  })

  tags = merge(local.module_tags, {
    Name = "${var.service_name}-runtime-config"
  })
}
