# Setup Guide: Harness IaCM + OpenTofu (TFC Migration Demo)

## Prerequisites

- **Harness SaaS** account with **Infrastructure as Code Management (IaCM)** enabled
- **OpenTofu CLI** (`tofu` >= 1.8), **AWS CLI** (`aws`), `kubectl`, and `jq` installed locally
- **AWS IAM OIDC Role** trusting your Harness account's OIDC provider (`https://<your-harness-url>/ng/api/oidc/account/<HARNESS_ACCOUNT_ID>`) with permissions for KMS, S3, DynamoDB, Lambda, IAM, SSM, CloudWatch Logs, and Secrets Manager
- **Kubernetes cluster** (e.g., Rancher Desktop, Docker Desktop K8s, kind, or EKS) running a Harness Kubernetes Delegate (`DELEGATE_NAME`) in `K8S_NAMESPACE` (default `harness-ci`)

## Quick Start (~10 Minutes)

```bash
# 1. Clone the repository
git clone https://github.com/scarolan/harness-iacm-opentofu.git
cd harness-iacm-opentofu

# 2. Configure environment
cp .env.example .env
# Edit .env with your HARNESS_ACCOUNT_ID, HARNESS_API_KEY, AWS_ROLE_ARN, and delegate connector refs

# 3. (Optional — only if using Harness Code instead of GitHub)
# Set GIT_SOURCE=harness_code in .env and run:
# ./scripts/publish-code.sh

# 4. Run preflight checks
./scripts/preflight.sh

# 5. Create dedicated project, Private Vault, AWS Secrets Manager, Variable Set, Workspaces & Pipelines
./scripts/setup.sh

# 6. Seed execution history (2 approvals in UI + automatic OPA failure + state import + drift)
./scripts/seed-history.sh
```

## What `setup.sh` Creates (Inside Dedicated Project `PROJECT_ID`)

| Entity | Identifier(s) | Purpose |
|---|---|---|
| **Harness Project** | `iacm_opentofu` (configurable) | Dedicated, isolated project created automatically if missing |
| **Git & AWS Connectors** | `github_opentofu_repo`, `aws_oidc_connector` | Anonymous GitHub clone (or Harness Code) + passwordless AWS OIDC |
| **Private Vault (k8s)** | `deploy/vault-private`, `svc/vault-private` | Internal `ClusterIP`-only Vault reached privately via the Delegate |
| **Vault Connector & Secret** | `vault_private_k8s`, `vault_observability_key` | Resolves `secret/platform/observability#api_key` over internal cluster network |
| **AWS Secrets Manager** | `aws_secrets_manager`, `asm_webhook_secret` | Passwordless OIDC lookup of `iacm-demo/<prefix>-webhook` |
| **IaCM Variable Set** | `platform_shared_secrets` | Replaces TFC Variable Sets; injects Vault + ASM secrets & tags into both workspaces |
| **OpenTofu Workspaces** | `tofu_aws_app`, `tofu_encrypted_state` | Fast serverless stacks: Workspace 1 uses Harness AES-256 state; Workspace 2 uses BYO S3 + AWS KMS client-side `encryption {}` |
| **OPA Policy Set** | `tofu_migration_governance` (+ 3 policies) | Sentinel-to-OPA guardrails: serverless/compute sizing, KMS encryption, mandatory tags |
| **Pipelines** | `tofu_provision`, `tofu_live_apply`, `tofu_drift`, `tofu_destroy` | Parameterized via `<+input>` so one pipeline set governs all workspaces |

## Sharing an AWS Account Across Multiple Demos

Set unique values in `.env` so resource names and secrets never collide:
- `PROJECT_ID=iacm_opentofu_<initials>`
- `NAME_PREFIX=tofu-demo-<initials>`
- `OWNER=<first.last>`

## Teardown

```bash
./scripts/teardown.sh                  # Destroys AWS resources & removes all entities inside PROJECT_ID
./scripts/teardown.sh --delete-project # Also deletes the empty PROJECT_ID project
```
`teardown.sh` always destroys `tofu_encrypted_state` **before** `tofu_aws_app` so the consumer state object is removed cleanly while its S3 backend bucket and KMS key still exist.
