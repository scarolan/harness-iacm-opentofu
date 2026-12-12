terraform {
  required_version = ">= 1.8.0"

  # OpenTofu Superpower #1: Variables inside `backend` blocks (Terraform still forbids this!).
  # Values flow straight from the Harness IaCM Workspace / Variable Set — no copy-pasted backend.hcl files.
  backend "s3" {
    bucket       = var.state_bucket
    key          = "workspaces/${var.name_prefix}/encrypted-lambda.tfstate"
    region       = var.aws_region
    use_lockfile = true
  }

  # OpenTofu Superpower #2: Client-side AES-GCM State & Plan Encryption using your AWS KMS key.
  # Even an S3 bucket admin reading raw objects only sees AES-GCM ciphertext (`encrypted_data`),
  # while Harness IaCM still renders Resources, Cost, Policy, and Drift cleanly.
  encryption {
    key_provider "aws_kms" "cmk" {
      kms_key_id = var.state_kms_key_arn
      region     = var.aws_region
      key_spec   = "AES_256"
    }

    method "aes_gcm" "state_encryption" {
      keys = key_provider.aws_kms.cmk
    }

    # Read-only fallback (`unencrypted`) never writes plaintext to S3 — every write uses `aes_gcm`
    # with your KMS key. Including `fallback` serves two critical purposes:
    #   1. Allows seamless first-run migration from an unencrypted TFC state file to KMS-encrypted S3.
    #   2. Allows Harness IaCM's post-apply `tofu state pull` -> `tofu show -json` sync to populate
    #      the Workspace Resources tab cleanly.
    method "unencrypted" "read_fallback" {}

    state {
      method = method.aes_gcm.state_encryption
      fallback {
        method = method.unencrypted.read_fallback
      }
    }

    plan {
      method = method.aes_gcm.state_encryption
      fallback {
        method = method.unencrypted.read_fallback
      }
    }
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 6.75.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
  }
}
