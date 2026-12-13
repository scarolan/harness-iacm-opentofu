# Harness IaCM + OpenTofu: HCP Terraform (TFC) Migration Demo

A self-contained, pure **OpenTofu** reference architecture and live demo for teams migrating from **HCP Terraform (Terraform Cloud)** to **Harness Infrastructure as Code Management (IaCM)**.

Provisions a fast, **$0-idle AWS serverless stack** (KMS, encrypted S3, DynamoDB `PAY_PER_REQUEST`, Lambda, SSM, CloudWatch) inside its own dedicated Harness project; an OpenTofu change runs end to end in about 1.5–2.5 minutes.

```text
Private Vault (k8s ClusterIP) ──┐
                                ├─▶ IaCM Variable Set ──┬─▶ tofu_aws_app (Harness AES-256 Encrypted State)
AWS Secrets Manager (OIDC) ─────┘                       └─▶ tofu_encrypted_state (BYO S3 + AWS KMS Client-Encrypted State)
                                                                     │
                       OpenTofu Plan ──▶ OPA policy set (Ex-Sentinel) ──▶ Infracost ──▶ IaCM Approval ──▶ Apply (the approved plan file) ──▶ Refresh State
```

## What This Demonstrates

- **Drop-In OpenTofu (`1.13+`) Compatibility** — Unchanged `.tf` files and `hashicorp/aws` provider blocks with Infracost estimation, resource inventory, and audit trails
- **One-Command TFC State Migration** — Import existing `terraform state pull` snapshots via [`scripts/migrate-tfc-state.sh`](scripts/migrate-tfc-state.sh) with automatic locking, version history, and visual state diffs
- **Dual Encrypted State Architectures:**
  - **Workspace 1 (`tofu_aws_app`):** Harness-managed AES-256 encrypted state (zero `backend` config)
  - **Workspace 2 (`tofu_encrypted_state`):** Customer AWS S3 backend (`use_lockfile = true` + dynamic `var.state_bucket`) with **OpenTofu client-side AWS KMS AES-GCM state & plan encryption (`encryption {}`)**
- **Private HashiCorp Vault & AWS Secrets Manager** — Shared **IaCM Variable Set** (`platform_shared_secrets`) resolving secrets just-in-time from an internal `ClusterIP`-only Vault (via Harness Delegate) and AWS Secrets Manager (via OIDC)
- **Safe Cross-Workspace State Sharing** — Upstream output consumption (`aws_ssm_parameter` + `terraform_remote_state` HTTP backend) without single-state-file lock collisions
- **Sentinel → OPA Governance & Drift Detection** — Side-by-side `.sentinel` to `.rego` policies, loaded as native IaCM policy sets (After Terraform Plan, Workspace On Save) that no pipeline can skip, blocking resources without KMS encryption, missing tags, and provisioned-capacity cost spikes before `apply`; plus field-level Lambda tag drift diffs
- **Approve What You Apply** — Plan, IaCM Approval, and Apply in one stage, so the apply uses the plan file the approver reviewed

## Quick Start

```bash
cp .env.example .env           # Fill in HARNESS_ACCOUNT_ID, HARNESS_API_KEY, AWS_ROLE_ARN
./scripts/preflight.sh         # Verify CLI tools, k8s delegate cluster, and AWS credentials
./scripts/setup.sh             # Creates dedicated project, Vault, ASM, Variable Set, Workspaces & Pipelines
./scripts/seed-history.sh      # Seeds clean runs, blocked OPA run, TFC state import, and drift (--auto-approve to skip UI clicks)
```

See [docs/SETUP.md](docs/SETUP.md) for detailed configuration (including Harness Code vs. GitHub options), [TALK_TRACK.md](TALK_TRACK.md) for the 20-minute presenter walkthrough, and [docs/TFC_MIGRATION_PLAYBOOK.md](docs/TFC_MIGRATION_PLAYBOOK.md) for the engineering migration guide.

## Repository Layout

```text
terraform/app-stack/           Workspace 1: KMS, BYO state bucket, enterprise module, serverless DynamoDB & Lambda
terraform/encrypted-s3-state/  Workspace 2: S3 + KMS client-side `encryption {}` + downstream Lambda dispatcher
modules/encrypted-service/     Certified module (KMS S3 + CloudWatch + SSM + Vault/ASM secret verification)
vault/k8s-private-vault.yaml   ClusterIP-only HashiCorp Vault pod deployed beside the Harness Delegate
policies/                      OPA Rego policies + `sentinel-originals/` side-by-side TFC Sentinel rules
pipelines/                     Parameterized OpenTofu pipelines (`tofu_provision`, `tofu_live_apply`, `tofu_drift`, `tofu_destroy`)
.harness/                      Reference GitHub connector & cron trigger
scripts/                       preflight, setup, publish-code, migrate-tfc-state, seed-history, trigger-drift, teardown
docs/SETUP.md                  Stand-up & multi-environment guide
docs/TFC_MIGRATION_PLAYBOOK.md Engineering guide: Rosetta Stone, state migration, OpenTofu & Sentinel-to-OPA
TALK_TRACK.md                  4-act presenter script with UI click paths & Q&A
```

## Cleanup

```bash
./scripts/teardown.sh
```

## License

Apache 2.0 — see [LICENSE](LICENSE).
