# Setup Guide: Harness IaCM + OpenTofu (TFC Migration Demo)

## Prerequisites

- **Harness SaaS** account with **Infrastructure as Code Management (IaCM)** enabled
- **OpenTofu CLI** (`tofu` >= 1.8), **AWS CLI** (`aws`), `kubectl`, and `jq` installed locally
- **AWS IAM OIDC Role** trusting your Harness account's OIDC provider (`https://<your-harness-url>/ng/api/oidc/account/<HARNESS_ACCOUNT_ID>`) with permissions for KMS, S3, DynamoDB, Lambda, IAM, SSM, CloudWatch Logs, and Secrets Manager
- **Kubernetes cluster** (e.g., Rancher Desktop, Docker Desktop K8s, kind, or EKS) running a Harness Kubernetes Delegate (`DELEGATE_NAME`) in `K8S_NAMESPACE` (default `harness-ci`). *Optional:* the cluster drives two separate choices:
  - **Pipeline runtime:** `RUNTIME_MODE=auto` (default) runs pipelines on the cluster when it's reachable and on Harness Cloud runners when it isn't. `RUNTIME_MODE=k8s` or `cloud` forces one.
  - **Private Vault:** if the cluster is reachable, `setup.sh` deploys the ClusterIP Vault and its connector. `vault_observability_key` is bound to that Vault only on the **k8s** runtime. A Harness Cloud runner can't resolve a secret that only the Delegate can reach: it receives an unresolved `${ngSecretManagerFunctor...}` placeholder with a new token on every run, so plans would change on every run. On the cloud runtime the secret is backed by AWS Secrets Manager instead.
  - **Laptop clusters behind a TLS-inspecting corporate proxy:** the k8s runtime fails at `init` with `unable to download Tofu installer ... x509: certificate signed by unknown authority`, because the IaCM plugin downloads OpenTofu at runtime and `CUSTOM_CA_BUNDLE_PATH` doesn't add the proxy's CA to the plugin image. Turn the proxy off while running the demo, add its root CA to the Delegate's build pods, or use `RUNTIME_MODE=cloud` (which gives up Private Vault). `setup.sh` warns when it detects the proxy.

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

# 6. Seed execution history (2 plan approvals + automatic OPA failure + state import + drift)
./scripts/seed-history.sh                 # click Approve on each run in the UI, or:
./scripts/seed-history.sh --auto-approve  # approves via the IaCM approvals API
```

## What `setup.sh` Creates (Inside Dedicated Project `PROJECT_ID`)

| Entity | Identifier(s) | Purpose |
|---|---|---|
| **Harness Project** | `iacm_opentofu` (configurable) | Dedicated, isolated project created automatically if missing |
| **Git & AWS Connectors** | `github_opentofu_repo`, `aws_oidc_connector` | Anonymous GitHub clone (or Harness Code) + passwordless AWS OIDC |
| **Private Vault (k8s)** | `deploy/vault-private`, `svc/vault-private` | Internal `ClusterIP`-only Vault reached privately via the Delegate |
| **Vault Connector & Secret** | `vault_private_k8s`, `vault_observability_key` | Resolves `secret/platform/observability#api_key` over internal cluster network |
| **AWS Secrets Manager** | `aws_secrets_manager`, `asm_webhook_secret` | Passwordless OIDC lookup of `iacm-demo/<prefix>_webhook_secret` (a timestamp suffix is added if that name is still in its ASM deletion window) |
| **IaCM Variable Set** | `platform_shared_secrets` | Replaces TFC Variable Sets; injects Vault + ASM secrets & tags into both workspaces |
| **OpenTofu Workspaces** | `tofu_aws_app`, `tofu_encrypted_state` | Fast serverless stacks: Workspace 1 uses Harness AES-256 state; Workspace 2 uses BYO S3 + AWS KMS client-side `encryption {}` |
| **OPA Policy Sets** | `tofu_plan_governance` (Terraform Plan, After Terraform Plan; 3 policies), `tofu_workspace_governance` (Workspace, On Save; 1 policy) | Sentinel-to-OPA guardrails evaluated by the platform on every plan / workspace save: serverless/compute sizing, KMS encryption, mandatory tags, OpenTofu-only workspaces |
| **Pipelines** | `tofu_provision`, `tofu_live_apply`, `tofu_drift`, `tofu_destroy` | Parameterized via `<+input>` so one pipeline set governs all workspaces. `tofu_provision` runs plan → IaCM Approval → apply in one stage, so the approved plan file is what gets applied |

## Sharing an AWS Account Across Multiple Demos

Set unique values in `.env` so resource names and secrets never collide:
- `PROJECT_ID=iacm_opentofu_<initials>`
- `NAME_PREFIX=tofu-demo-<initials>`
- `OWNER=<first.last>`

## Teardown

```bash
./scripts/teardown.sh                    # Destroys AWS resources & removes entities inside PROJECT_ID (keeps pipelines)
./scripts/teardown.sh --delete-pipelines # Also deletes the four pipelines
./scripts/teardown.sh --delete-project   # Also deletes the PROJECT_ID project
```
Pipelines are kept by default because Harness keys execution logs by pipeline ID and run number: a deleted and re-created pipeline restarts at run 1, and its new runs can show old runs' step logs. `setup.sh` updates the kept pipelines in place.

`teardown.sh` force-deletes the demo's AWS Secrets Manager secrets (no recovery window) when the AWS CLI is logged in, so the next `setup.sh` can reuse the names.
`teardown.sh` always destroys `tofu_encrypted_state` **before** `tofu_aws_app` so the consumer state object is removed cleanly while its S3 backend bucket and KMS key still exist.
