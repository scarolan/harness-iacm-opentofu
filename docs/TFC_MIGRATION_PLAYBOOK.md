# TFC (HCP Terraform) → Harness IaCM + OpenTofu Migration Playbook

Engineering reference guide for platform and SRE teams migrating from **HCP Terraform (Terraform Cloud)** to **Harness IaCM** and **OpenTofu**.

---

## 1. Concept & RBAC Rosetta Stone

| HCP Terraform (TFC) | Harness IaCM + OpenTofu | Migration Notes |
|---|---|---|
| **TFC Organization** | **Harness Organization** | Org Admins manage projects, templates, connectors, and shared Variable Sets within their organization without requiring Account Admin access. |
| **TFC Project** | **Harness Project** | Group workspaces by domain or environment (`iacm_opentofu`, `shared_network`, `serverless_platform`). |
| **TFC Workspace** | **IaCM Workspace** | 1:1 mapping to an isolated OpenTofu state file. |
| **TFC Variable Set** | **IaCM Variable Set** | Scoped at Account, Org, or Project level; supports plaintext variables and external secret references (HashiCorp Vault, AWS Secrets Manager, etc.). |
| **TFC Private Registry** | **IaCM Module Registry** | Publishes internal Git-backed OpenTofu/Terraform modules by semantic version tag (`v1.0.0`). |
| **TFC Agents** | **Harness Delegate** | Runs inside your VPC / Kubernetes cluster (`KubernetesDirect`) with full control over container image, CA certs, IAM role (IRSA), and private network routing. |
| **Sentinel Policy Sets** | **Harness Policy Management (OPA)** | Open-standard Rego policies in policy sets attached to an entity and event: Workspace On Save (design-time), Terraform Plan After Terraform Plan (pre-apply), Terraform State, and Pipeline Save/Run. Entity-attached sets are evaluated by the platform, so a pipeline can't skip them (like TFC mandatory policy sets). |
| **State Access Control** | **`iac_workspace_accessstate`** | Running plans and applies is Pipeline Execute; downloading raw `.tfstate` is this separate permission, so engineers can run pipelines without state access. |
| **Run approval ("Confirm & Apply")** | **IaCM Approval step** + **`iac_workspace_approve`** | Put plan, approval, and apply in one IaCM stage so Apply uses the approved plan file. Approving is its own permission, so approvers can be a different group from the people who run pipelines. |

---

## 2. Extracting & Migrating State Files

### Option A: Migrate to Harness-Managed Encrypted State (Fastest Off-Ramp)
1. **Pull state from TFC:**
   ```bash
   terraform state pull > terraform.tfstate
   ```
2. **Remove the TFC `cloud {}` / `backend "remote" {}` block** from your `.tf` files (Harness manages AES-256 encrypted state automatically when no `backend` block is present).
3. **Upload state to the target Harness IaCM workspace** (requires `iac_workspace_accessstate`):
   ```bash
   curl -fsSL -X POST \
     "${HARNESS_BASE_URL}/gateway/iacm/api/orgs/${ORG_ID}/projects/${PROJECT_ID}/workspaces/${WORKSPACE_ID}/terraform-backend?accountIdentifier=${HARNESS_ACCOUNT_ID}" \
     -H "x-api-key: ${HARNESS_API_KEY}" \
     -H "Content-Type: application/json" \
     --data-binary "@terraform.tfstate"
   ```
   *(Or copy the `backend "http"` snippet from the workspace's **CLI Integration** tab and run `tofu init -migrate-state` locally.)*
4. **Validate:** Trigger an OpenTofu **Plan** in Harness IaCM and verify **`0 to add, 0 to change, 0 to destroy`**.

### Option B: Migrate to Customer AWS S3 + KMS Client-Side Encryption (OpenTofu 1.8+)
OpenTofu supports **variables inside `backend` blocks** and **client-side AES-GCM KMS state & plan encryption**, neither of which the Terraform CLI offers (HCP Terraform's closest equivalent, HYOK, is Premium-only), plus **native S3 lockfiles (`use_lockfile = true`)** (also in Terraform 1.10+) so no DynamoDB lock table is needed:

```hcl
terraform {
  backend "s3" {
    bucket       = var.state_bucket
    key          = "workspaces/${var.service_name}/terraform.tfstate"
    region       = var.aws_region
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "cmk" {
      kms_key_id = var.state_kms_key_arn
      region     = var.aws_region
      key_spec   = "AES_256"
    }
    method "aes_gcm" "default" {
      keys = key_provider.aws_kms.cmk
    }
    # Read-only fallback: every write uses AES-GCM KMS encryption; the fallback only lets OpenTofu
    # READ plaintext state. Needed to migrate an unencrypted TFC state file in, and kept because
    # Harness IaCM's post-apply sync runs `tofu show -json` on the state `tofu state pull` decrypted.
    method "unencrypted" "read_fallback" {}
    state {
      method = method.aes_gcm.default
      fallback {
        method = method.unencrypted.read_fallback
      }
    }
    plan {
      method = method.aes_gcm.default
      fallback {
        method = method.unencrypted.read_fallback
      }
    }
  }
}
```
> **IAM & `init` note:** Grant `kms:Encrypt`, `kms:Decrypt`, `kms:GenerateDataKey`, and `kms:DescribeKey` on the CMK plus `s3:GetObject`, `s3:PutObject`, `s3:DeleteObject`, and `s3:ListBucket` on the state bucket. Because OpenTofu evaluates `backend {}` and `encryption {}` during `tofu init` (before `-var-file` is passed to `plan`), expose `TF_VAR_state_bucket` and `TF_VAR_state_kms_key_arn` as workspace/Variable Set **environment variables**.

---

## 3. Cross-Workspace State Sharing Guidance

**Avoid pointing multiple workspaces at a single shared writable `.tfstate` file.** Doing so causes state lock collisions during concurrent pipeline runs and causes each workspace to treat the other's resources as drift or deletions.

Instead, keep **one state file per workspace** and share upstream outputs read-only:

1. **Decoupled Cloud Parameter / Variable Set (Recommended):** Producer workspace writes shared identifiers (`kms_key_arn`, `events_table_name`, `vpc_id`) to KMS-encrypted AWS SSM Parameter Store (`aws_ssm_parameter`), and downstream workspaces read `data "aws_ssm_parameter"`. See [`terraform/app-stack/main.tf`](../terraform/app-stack/main.tf) and [`terraform/encrypted-s3-state/main.tf`](../terraform/encrypted-s3-state/main.tf).
2. **`data "terraform_remote_state"` (1:1 replacement for `tfe_outputs`):**
   - **S3 backend:** Point `data "terraform_remote_state"` at the producer's S3 state key with read-only IAM permissions.
   - **Harness-managed state:** Copy the HTTP backend URL from the producer workspace's **CLI Integration** tab and pass `TF_HTTP_USERNAME=harness` and `TF_HTTP_PASSWORD=<read-only-service-account-token>` via an IaCM Variable Set.

---

## 4. OpenTofu Provider & Module Compatibility

- **Zero HCL Changes for Providers:** OpenTofu keeps existing provider addresses (`hashicorp/aws`, `hashicorp/vault`, `hashicorp/archive`, `newrelic/newrelic`, `datadog/datadog`, etc.) with no `.tf` modifications.
- **Control Where Providers Come From:** By default OpenTofu downloads providers from `registry.opentofu.org`. For a locked-down supply chain, pin exact versions in `required_providers`, serve them from a provider mirror baked into a hardened IaCM plugin image (CLI config with a `filesystem_mirror` and no `direct {}`), and pin the OpenTofu version with a Workspace On Save policy. Plan-time policies can't enforce this, because they run after `init` has downloaded providers.
- **State Compatibility:** Terraform `1.5.x`–`1.9.x` state v4 files are drop-in compatible with OpenTofu `1.8+`. When enabling OpenTofu client-side `encryption {}` on an existing unencrypted state file, include an `unencrypted` `fallback {}` so the first run can read the plaintext state; every write after that is encrypted. Outside Harness you would then remove the fallback and set `enforced = true`. On Harness IaCM, keep the read fallback: the post-apply resource sync reads the decrypted output of `tofu state pull`.
- **Multi-Platform Provider Lockfiles:** Generate `.terraform.lock.hcl` across developer and runner architectures:
  ```bash
  tofu providers lock -platform=linux_amd64 -platform=linux_arm64 -platform=darwin_arm64
  ```
- **Official Documentation Links:**
  - OpenTofu Migration Guide: https://opentofu.org/docs/intro/migration/
  - OpenTofu State & Plan Encryption: https://opentofu.org/docs/language/state/encryption/
  - Harness IaCM State Migration: https://developer.harness.io/docs/infra-as-code-management/workspaces/migrate-to-iacm/
  - Harness IaCM Variable Sets: https://developer.harness.io/docs/infra-as-code-management/configuration-management/variable-sets/

---

## 5. Sentinel → OPA (Rego) Translation Cheat Sheet

Both TFC Sentinel (`tfplan/v2`) and Harness OPA inspect the standard JSON plan output (`resource_changes[]`). In a Harness **Terraform Plan** policy set, `input` is the full plan JSON, so `input.resource_changes` works as-is.

| Concept | TFC Sentinel (`tfplan/v2`) | Harness OPA (`Rego`) |
|---|---|---|
| Entrypoint | `main = rule { ... }` (must return `true`) | `deny[msg] { ... }` (blocks when `deny` is non-empty; `msg` renders in UI) |
| Iterate resources | `filter tfplan.resource_changes as _, rc { ... }` | `resource := input.resource_changes[_]` |
| Post-change attributes | `rc.change.after.<attr>` | `resource.change.after.<attr>` |
| Set membership | `val in ["PAY_PER_REQUEST"]` | `import future.keywords.in` + `val in {"PAY_PER_REQUEST"}` |
| Developer feedback | Boolean `false` unless `print()` added | Formatted `msg := sprintf("⛔ BLOCKED: ...", [...])` shown in the plan's policy evaluation |

Working side-by-side examples in [`policies/sentinel-originals/`](../policies/sentinel-originals/) and [`policies/`](../policies/):
- `restrict-cost-and-sizing.sentinel` → `restrict-cost-and-sizing.rego`
- `require-kms-encryption.sentinel` → `require-encryption.rego`
- `require-mandatory-tags.sentinel` → `require-tags.rego`
- `workspace-opentofu-only.rego` (Design-Time governance on Workspace Save)

`scripts/setup.sh` loads the three plan policies into the **Terraform Plan / After Terraform Plan** set `tofu_plan_governance`, and the workspace policy into the **Workspace / On Save** set `tofu_workspace_governance`. Policy set API values: `type: terraformPlan`, `action: afterTerraformPlan`; `type: workspace`, `action: onsave`.
