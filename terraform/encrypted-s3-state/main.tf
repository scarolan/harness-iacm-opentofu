# Cross-Workspace State Sharing
# Pattern A (Decoupled): Read KMS-encrypted foundation outputs published by Workspace 1 (`tofu_aws_app`).
data "aws_ssm_parameter" "foundation" {
  name            = "/platform/${var.environment}/${var.name_prefix}/shared-outputs"
  with_decryption = true
}

# Pattern B (Direct HTTP State Read — TFC `tfe_outputs` equivalent):
# Reads Workspace 1's Harness-managed state file read-only via Harness's HTTP backend when configured
# (authenticate via TF_HTTP_USERNAME=harness & TF_HTTP_PASSWORD=<secret> in the Variable Set).
data "terraform_remote_state" "foundation" {
  count   = var.remote_state_http_url != "" ? 1 : 0
  backend = "http"

  config = {
    address = var.remote_state_http_url
  }
}

locals {
  foundation  = jsondecode(nonsensitive(data.aws_ssm_parameter.foundation.value))
  kms_key_arn = length(data.terraform_remote_state.foundation) > 0 ? data.terraform_remote_state.foundation[0].outputs.kms_key_arn : local.foundation.kms_key_arn
}

# Downstream Serverless Event Consumer / Dispatcher
data "archive_file" "dispatcher_zip" {
  type        = "zip"
  output_path = "${path.module}/.build/dispatcher.zip"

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
                  "upstream_table": os.environ.get("UPSTREAM_EVENTS_TABLE"),
                  "environment": os.environ.get("ENVIRONMENT"),
                  "managed_by": "Harness IaCM + OpenTofu (KMS Client-Encrypted State)"
              })
          }
    EOT
  }
}

resource "aws_iam_role" "dispatcher" {
  name = "${var.name_prefix}-${var.environment}-dispatcher-role"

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
    Name = "${var.name_prefix}-${var.environment}-dispatcher-role"
  }
}

resource "aws_iam_role_policy_attachment" "dispatcher_logs" {
  role       = aws_iam_role.dispatcher.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_lambda_function" "dispatcher" {
  function_name    = "${var.name_prefix}-${var.environment}-dispatcher"
  description      = "Serverless event dispatcher managed via OpenTofu KMS-encrypted S3 state"
  role             = aws_iam_role.dispatcher.arn
  handler          = "index.handler"
  runtime          = "python3.12"
  filename         = data.archive_file.dispatcher_zip.output_path
  source_code_hash = data.archive_file.dispatcher_zip.output_base64sha256
  timeout          = 15
  kms_key_arn      = local.kms_key_arn

  environment {
    variables = {
      SERVICE_NAME           = "${var.name_prefix}-dispatcher"
      UPSTREAM_EVENTS_TABLE  = local.foundation.events_table_name
      ENVIRONMENT            = var.environment
      OBSERVABILITY_ENDPOINT = var.observability_endpoint
      VAULT_SECRET_HASH      = nonsensitive(substr(sha256(var.observability_api_key), 0, 12))
      ASM_SECRET_HASH        = nonsensitive(substr(sha256(var.partner_webhook_secret), 0, 12))
    }
  }

  tags = {
    Name       = "${var.name_prefix}-dispatcher"
    CostCenter = var.cost_center
  }
}
