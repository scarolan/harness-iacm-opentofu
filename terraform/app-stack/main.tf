data "aws_caller_identity" "current" {}

# 1. Customer-Managed KMS Key (encrypts S3, DynamoDB, Lambda env, SSM, and Workspace 2's state)
resource "aws_kms_key" "workload" {
  description             = "CMK for ${var.name_prefix} (${var.environment}) serverless stack and OpenTofu state"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  tags = {
    Name = "${var.name_prefix}-cmk"
  }
}

resource "aws_kms_alias" "workload" {
  name          = "alias/${var.name_prefix}-${var.environment}"
  target_key_id = aws_kms_key.workload.key_id
}

# 2. Dedicated S3 bucket used by Workspace 2 (`tofu_encrypted_state`) to showcase BYO S3 backend
#    with OpenTofu native client-side AWS KMS AES-GCM state encryption (`use_lockfile = true`).
resource "aws_s3_bucket" "byo_state" {
  bucket        = lower("${var.name_prefix}-tfstate-${data.aws_caller_identity.current.account_id}-${var.environment}")
  force_destroy = true

  tags = {
    Name       = "${var.name_prefix}-byo-state"
    Purpose    = "opentofu-client-encrypted-state"
    CostCenter = var.cost_center
  }
}

resource "aws_s3_bucket_versioning" "byo_state" {
  bucket = aws_s3_bucket.byo_state.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "byo_state" {
  bucket = aws_s3_bucket.byo_state.id

  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = aws_kms_key.workload.arn
      sse_algorithm     = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "byo_state" {
  bucket = aws_s3_bucket.byo_state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# 3. Certified Enterprise Module: consumes secrets from BOTH Private Vault and AWS Secrets Manager
#    injected via the shared Harness IaCM Variable Set (`platform_shared_secrets`).
module "core_service" {
  source = "../../modules/encrypted-service"

  service_name           = "${var.name_prefix}-core"
  environment            = var.environment
  kms_key_arn            = aws_kms_key.workload.arn
  observability_endpoint = var.observability_endpoint
  observability_api_key  = var.observability_api_key
  partner_webhook_secret = var.partner_webhook_secret

  tags = {
    ReleaseLabel = var.release_label
    CostCenter   = var.cost_center
  }
}

# 4. Serverless Event Table (PAY_PER_REQUEST = $0 idle). Switching to PROVISIONED 500/500 is blocked
#    by the Sentinel-to-OPA cost policy at the Plan step. Infracost prices it at about +$306/mo, but a
#    denied plan stops before cost estimation runs, so the blocked run itself has no estimate.
resource "aws_dynamodb_table" "events" {
  name           = "${var.name_prefix}-${var.environment}-events"
  billing_mode   = var.dynamodb_billing_mode
  read_capacity  = var.dynamodb_billing_mode == "PROVISIONED" ? var.dynamodb_read_capacity : null
  write_capacity = var.dynamodb_billing_mode == "PROVISIONED" ? var.dynamodb_write_capacity : null
  hash_key       = "event_id"

  attribute {
    name = "event_id"
    type = "S"
  }

  server_side_encryption {
    enabled     = var.enable_kms_encryption
    kms_key_arn = var.enable_kms_encryption ? aws_kms_key.workload.arn : null
  }

  tags = {
    Name         = "${var.name_prefix}-events"
    Environment  = var.environment
    CostCenter   = var.cost_center
    ReleaseLabel = var.release_label
  }
}

# 5. Fast Serverless Event Ingestor Lambda (applies in seconds, $0 idle cost, target for live
#    variable updates and out-of-band tag drift detection).
data "archive_file" "ingestor_zip" {
  type        = "zip"
  output_path = "${path.module}/.build/ingestor.zip"

  source {
    filename = "index.py"
    content  = <<-EOT
      import json
      import os

      def handler(event, context):
          return {
              "statusCode": 200,
              "body": json.dumps({
                  "service": os.environ.get("SERVICE_NAME"),
                  "table": os.environ.get("EVENTS_TABLE"),
                  "release": os.environ.get("RELEASE_LABEL"),
                  "managed_by": "Harness IaCM + OpenTofu"
              })
          }
    EOT
  }
}

resource "aws_iam_role" "ingestor" {
  name = "${var.name_prefix}-${var.environment}-ingestor-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "sts:AssumeRole"
        Principal = { Service = "lambda.amazonaws.com" }
      }
    ]
  })

  tags = {
    Name = "${var.name_prefix}-${var.environment}-ingestor-role"
  }
}

resource "aws_iam_role_policy_attachment" "ingestor_logs" {
  role       = aws_iam_role.ingestor.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_lambda_function" "ingestor" {
  function_name    = "${var.name_prefix}-${var.environment}-ingestor"
  description      = "Serverless event ingestor managed by Harness IaCM + OpenTofu"
  role             = aws_iam_role.ingestor.arn
  handler          = "index.handler"
  runtime          = "python3.12"
  memory_size      = var.lambda_memory_mb
  timeout          = 15
  filename         = data.archive_file.ingestor_zip.output_path
  source_code_hash = data.archive_file.ingestor_zip.output_base64sha256
  kms_key_arn      = aws_kms_key.workload.arn

  environment {
    variables = {
      SERVICE_NAME           = "${var.name_prefix}-ingestor"
      EVENTS_TABLE           = aws_dynamodb_table.events.name
      RELEASE_LABEL          = var.release_label
      OBSERVABILITY_ENDPOINT = var.observability_endpoint
    }
  }

  tags = {
    Name         = var.name_prefix
    Environment  = var.environment
    CostCenter   = var.cost_center
    ReleaseLabel = var.release_label
  }
}

# 6. Cross-Workspace Output Publication: shares foundation ARNs safely with downstream OpenTofu
#    workspaces (`tofu_encrypted_state`) without sharing a single writable state file.
resource "aws_ssm_parameter" "shared_foundation" {
  name        = "/platform/${var.environment}/${var.name_prefix}/shared-outputs"
  description = "Foundation outputs shared safely with downstream OpenTofu workspaces"
  type        = "SecureString"
  key_id      = aws_kms_key.workload.arn
  value = jsonencode({
    kms_key_arn       = aws_kms_key.workload.arn
    state_bucket_name = aws_s3_bucket.byo_state.bucket
    events_table_name = aws_dynamodb_table.events.name
    events_table_arn  = aws_dynamodb_table.events.arn
    log_group_name    = module.core_service.log_group_name
  })

  tags = {
    Name       = "${var.name_prefix}-shared-outputs"
    CostCenter = var.cost_center
  }
}
