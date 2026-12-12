# CLAUDE.md — Harness IaCM + OpenTofu (TFC Migration Demo)

> Context for AI coding agents working in `harness-iacm-opentofu`.

## Overview

This is a **public, shareable** Harness Infrastructure as Code Management (IaCM) + **OpenTofu** reference repository for migrating from HCP Terraform (Terraform Cloud).

- **Pure OpenTofu only** (no Ansible, no Helm, no EC2/VPC/SSH/Route53).
- **Fast AWS serverless stack** (KMS, S3, DynamoDB `PAY_PER_REQUEST`, Lambda, SSM, CloudWatch) that provisions in ~30 seconds with ~$0 idle compute cost.
- **Dedicated Harness project** (`PROJECT_ID`, defaulting to `iacm_opentofu`), created automatically by `scripts/setup.sh`.
- **Public-repo hygiene:** Never commit real account IDs, API keys, internal hostnames, corporate CA bundles, or customer/stakeholder names. Keep all environment-specific values in `.env` (gitignored).

## Key Components

1. **`terraform/app-stack/` (`tofu_aws_app`):** Uses Harness-managed AES-256 encrypted state (no `backend` block). Provisions KMS, the S3 bucket for Workspace 2's state, `modules/encrypted-service`, DynamoDB (`PAY_PER_REQUEST` default; `PROVISIONED` 500/500 triggers Infracost spike + OPA deny), and the ingestor Lambda.
2. **`terraform/encrypted-s3-state/` (`tofu_encrypted_state`):** Uses BYO AWS S3 (`use_lockfile = true`, dynamic `var.state_bucket`) + OpenTofu native client-side AWS KMS AES-GCM `encryption {}` (`state` and `plan` enforced), reads shared foundation outputs from Workspace 1, and deploys a downstream dispatcher Lambda.
3. **`vault/k8s-private-vault.yaml` + `platform_shared_secrets`:** Deploys a `ClusterIP`-only Vault pod in the delegate's Kubernetes namespace and binds both Private Vault and AWS Secrets Manager (OIDC) secrets into a shared IaCM Variable Set.
4. **`policies/`:** Side-by-side TFC `.sentinel` rules (`policies/sentinel-originals/`) and OPA Rego policies (`restrict-cost-and-sizing.rego`, `require-encryption.rego`, `require-tags.rego`, `workspace-opentofu-only.rego`).
5. **`pipelines/`:** Four `<+input>`-parameterized pipelines (`tofu-provision.yaml`, `tofu-live-apply.yaml`, `tofu-drift.yaml`, `tofu-destroy.yaml`) rendered with `.env` identifiers via `scripts/setup.sh`.

## Validation Checklist After Edits

- `tofu -chdir=. fmt -check -recursive`
- `tofu -chdir=terraform/app-stack validate`
- `tofu -chdir=terraform/encrypted-s3-state validate -var="state_bucket=test" -var="state_kms_key_arn=arn:aws:kms:us-east-1:123456789012:alias/test"`
- `opa check --v0-compatible policies/*.rego`
- `bash -n scripts/*.sh`
- Always keep `tofu_encrypted_state` destroyed **before** `tofu_aws_app` in `scripts/teardown.sh`.
