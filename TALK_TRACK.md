# Talk Track: Migrating from HCP Terraform (TFC) to Harness IaCM + OpenTofu

## Audience & Mindset

This demo is designed for **SREs and Infrastructure Engineers who use Terraform Cloud (HCP Terraform) every day, are brand new to Harness, and have been tasked with migrating quickly**.

They are focused on five practical engineering questions:
1. *"Do we have to rewrite our `.tf` files, modules, or provider blocks (`hashicorp/aws`, observability providers, etc.) for OpenTofu?"* (**No.**)
2. *"How do we pull existing `.tfstate` files out of TFC and into Harness without disrupting live AWS workloads—and how is state encrypted?"*
3. *"How do we connect to a **private HashiCorp Vault** (inside a VPC) or **AWS Secrets Manager** and replace TFC Variable Sets?"*
4. *"How do TFC Organizations, Projects, Workspaces, Agents, Private Module Registry, and Sentinel policies map to Harness?"*
5. *"How does infrastructure provisioning hand off cleanly to serverless / batch deployment pipelines?"*

> **Presenter Rule:** Lead with **reassurance**, not disruption. Every TFC concept has a direct 1:1 counterpart in Harness IaCM—and OpenTofu adds native client-side KMS state encryption and dynamic backend variables that Terraform does not offer.

---

## Before You Start (2-Minute Prep)

1. Confirm your Kubernetes delegate cluster is running and both pods are `Running` in your delegate namespace (default `harness-ci`):
   ```bash
   kubectl -n harness-ci get pods,svc
   ```
   *(Notice `service/vault-private` is `ClusterIP` with `EXTERNAL-IP: <none>`—you will show this live in Act 2!)*
2. Run `./scripts/preflight.sh` — checks `tofu`, `aws`, `kubectl`, the dedicated project (`iacm_opentofu`), workspaces (`tofu_aws_app`, `tofu_encrypted_state`), Variable Set (`platform_shared_secrets`), and secret manager connectors.
3. Open Harness UI → your Organization → Project **`IaCM OpenTofu Demo` (`iacm_opentofu`)** → **Infrastructure as Code Management**.
4. Confirm in **`tofu_aws_app`** (`OpenTofu - Serverless Core Stack (Harness State)`):
   - Latest provision succeeded (KMS + encrypted S3 + DynamoDB `PAY_PER_REQUEST` + Lambda ingestor, ~$1/mo baseline)
   - Pre-seeded **failed** run exists (`PROVISIONED` 500 RCU / 500 WCU + unencrypted DynamoDB blocked by `TFC Sentinel-to-OPA Governance`)
   - **State** tab shows multiple versions (from `migrate-tfc-state.sh --demo`)
   - **Drift** badge is active on `aws_lambda_function.ingestor`
5. Confirm in **`tofu_encrypted_state`** (`OpenTofu - Serverless Dispatcher (S3 + KMS State)`):
   - Provision succeeded (`aws_lambda_function.dispatcher` deployed with BYO S3 + AWS KMS client-side `encryption {}`).

---

## Act 0: The 2-Minute "TFC → Harness Rosetta Stone" (Calm the Panic)

Start on **IaCM → Workspaces** inside project `iacm_opentofu`.

> *"Many of you are looking at Harness for the first time while working against a tight TFC migration deadline. Before we click into a run, here is the 60-second mental map—because almost everything you use in TFC maps 1-to-1."*

Walk the top breadcrumb (`Account` → `Organization` → `Project: IaCM OpenTofu Demo` → `Workspaces`):
- **TFC Organization** → **Harness Organization** (isolated admin & RBAC boundary per business unit).
- **TFC Project** → **Harness Project** (`iacm_opentofu` — groups related workspaces, pipelines, and connectors).
- **TFC Workspace** → **Harness IaCM Workspace** — exact same rule: **one workspace = one isolated OpenTofu state file**.
- **Granular RBAC:** Point out that SREs can be granted `Workspace View`, `Plan`, and `Apply` *without* granting raw `Access State` (`iac_workspace_accessstate`).

---

## Act 1: Unchanged HCL, State Migration & Encrypted State (6 Min)

### 1. Zero-Rewrite OpenTofu Compatibility
Click into **`OpenTofu - Serverless Core Stack (Harness State)` (`tofu_aws_app`)** → **Configuration**.
- Point to **Provisioner: `OpenTofu 1.13.11`**.
- Show `terraform/app-stack/versions.tf`:
  > *"Look at `required_providers`: it still says `source = \"hashicorp/aws\"`. Your `.tf` files stay `.tf`. Your AWS, Vault, and observability provider blocks don't change—OpenTofu resolves them automatically from `registry.opentofu.org`. Existing Terraform 1.5+ state files migrate straight in without recreating a single resource."*

### 2. Pulling State from TFC & Zero-Diff Import
Click the **State** tab on `tofu_aws_app`.
- Show the version history and click **Compare / Diff** between state revisions:
  > *"Migrating state out of TFC is two commands: `terraform state pull > terraform.tfstate`, followed by a single `POST` to this workspace's `/terraform-backend` endpoint (`scripts/migrate-tfc-state.sh`)—or `tofu init -migrate-state` using the snippet on the **CLI Integration** tab. Then you run an OpenTofu plan and verify **`0 to add, 0 to change, 0 to destroy`** before cutting over."*

### 3. Encrypted State — Two Enterprise Patterns
Contrast the two workspaces side by side:
1. **Path A — Harness-Managed Encrypted State (`tofu_aws_app`):**
   > *"Fastest TFC off-ramp: delete your `cloud {}` block, commit no `backend` block at all, and import state. Harness encrypts state at rest with **AES-256** and in transit over **TLS 1.3**, handles state locking automatically, and gives you version history and rollback right in the UI."*
2. **Path B — Customer AWS S3 + KMS Client-Side Encryption (`tofu_encrypted_state`):**
   Open **`OpenTofu - Serverless Dispatcher (S3 + KMS State)`** and show `terraform/encrypted-s3-state/versions.tf`:
   > *"If security wants state inside your own AWS account encrypted with your own KMS key, OpenTofu gives you two capabilities Terraform never had. First, look at `backend \"s3\"`: OpenTofu lets us pass `var.state_bucket` and `use_lockfile = true`—variables right inside the backend block, and native S3 lockfiles with no DynamoDB lock table. Second, look at `encryption {}`: OpenTofu encrypts both the **state** and the **plan** client-side using AES-GCM with your AWS KMS key *before* a single byte leaves your runner. Even an S3 admin reading the raw object only sees ciphertext—yet Harness still renders your **Resources** tab, cost estimates, and drift."*

### 4. Cross-Workspace State Sharing (Without Single-State Lock Collisions)
Point to `data "aws_ssm_parameter" "foundation"` and `data "terraform_remote_state" "foundation"` in `terraform/encrypted-s3-state/main.tf`:
> *"Teams often ask whether multiple workspaces should share a single `.tfstate` file. Don't point multiple workspaces at one writable state file—you'll hit lock contention and false drift. Instead, keep one state file per workspace and share outputs read-only—either via `data \"terraform_remote_state\"` against Harness's HTTP backend (just like `tfe_outputs` in TFC) or via KMS-encrypted SSM parameters, which is how `tofu_encrypted_state` consumes the KMS key and DynamoDB table from `tofu_aws_app`."*

---

## Act 2: Private Vault, AWS Secrets Manager, Runners & Scale (6 Min)

### 1. Runners = Harness Delegate Inside Your Private Network
Show your terminal briefly:
```bash
kubectl -n harness-ci get pods,svc
```
Point to your Kubernetes delegate and `service/vault-private` (`TYPE: ClusterIP`, `EXTERNAL-IP: <none>`):
> *"In TFC you ran TFC Agents for private network access. In Harness, that's the **Harness Delegate** running in your VPC. You control the runner image, custom CA certs, CPU/memory, and IAM role. Notice `vault-private` right beside it: it's `ClusterIP` only—zero public IP, unreachable from the internet or Harness SaaS. Only the Delegate inside the cluster can reach it."*

### 2. Replacing TFC Variable Sets with Private Vault + AWS Secrets Manager
Open **IaCM Settings → Variable Sets → `Platform Shared Secrets & Tags` (`platform_shared_secrets`)**:
- Point out the variables and secret references:
  - `cost_center = CC-1042` & `observability_endpoint` (shared organization config)
  - `observability_api_key` → **`vault_private_k8s`** (fetched at runtime from Private Vault `secret/platform/observability#api_key` via the Delegate!)
  - `partner_webhook_secret` → **`aws_secrets_manager`** (fetched passwordlessly via **AWS OIDC** `sts:AssumeRoleWithWebIdentity` from AWS Secrets Manager—zero static AWS keys!)
> *"Define shared credentials once in an **IaCM Variable Set** at Org or Project scope, back them with **Private Vault** or **AWS Secrets Manager**, and attach the set to hundreds of workspaces. Harness never stores the secret plaintext—the Delegate resolves it at runtime and masks it everywhere in logs."*

### 3. Enterprise Modules & Workspace Templates
- Point to `module "core_service"` (`modules/encrypted-service`) and **IaCM → Module Registry**:
  > *"Internal wrapper modules register in Harness's **Private Module Registry** straight from Git tags (`v1.0.0`, `v1.1.0`), right alongside public modules from `registry.opentofu.org`."*
- Point to `.harness/templates/aws-opentofu-workspace.yaml`:
  > *"Instead of configuring migrated TFC workspaces by hand, platform teams publish one **Workspace Template** locking the OpenTofu version, AWS OIDC connector, shared Variable Set, and default governed pipelines."*

---

## Act 3: Sentinel → OPA, Cost Visibility & Drift Detection (4 Min)

### 1. Side-by-Side Sentinel to OPA Translation
Show `policies/sentinel-originals/require-kms-encryption.sentinel` next to `policies/require-encryption.rego` (and `docs/TFC_MIGRATION_PLAYBOOK.md`):
> *"Sentinel is proprietary; Harness uses **Open Policy Agent (OPA)**, the CNCF standard. Both evaluate the same `resource_changes` JSON from `tofu show -json`, so translating a Sentinel rule to Rego is typically 15 lines of code."*

### 2. The Blocked Execution + Infracost
Open **`tofu_aws_app` → Executions** and click into the **Failed** `tofu_provision` run:
- Show the **Plan** step succeeded and **Infracost** flagged switching DynamoDB from `PAY_PER_REQUEST` (`$1/mo` stack total) to `PROVISIONED` 500 RCU / 500 WCU (**`+$306/mo (+30,587%)`**).
- Click the failed **`Sentinel-to-OPA Governance Gate`** step and read the deny messages:
  - `⛔ BLOCKED [Cost & Sizing]: DynamoDB table aws_dynamodb_table.events uses 'PROVISIONED' billing mode (500 RCU / 500 WCU). Non-prod tables must use 'PAY_PER_REQUEST'.`
  - `⛔ BLOCKED [Encryption]: DynamoDB table aws_dynamodb_table.events must enable customer-managed KMS server_side_encryption.`
> *"Caught in under 45 seconds before `apply`, before an approver is paged, and before a dollar is spent. Plus, Harness can evaluate OPA **on Workspace Save**—catching misconfigured workspaces before a runner even starts."*

### 3. Approval Audit Trail & Out-of-Band Drift
- Click a **Succeeded** `tofu_provision` run → show the **Approval** stage (`who approved`, `when`, `plan summary`, `KMS verified`).
- Return to **`tofu_aws_app`** → click the **Drifted** indicator:
  > *"Someone changed the `ReleaseLabel` tag on our serverless resources to `console-hotfix-drift` in AWS. Harness's drift detection caught it and displays a field-by-field expected-vs-actual diff."*

---

## Act 4: Live 30-Second Serverless OpenTofu Run & CD Handoff (3 Min)

1. In **`tofu_aws_app` → Connectors & Variables**, update `release_label` from `2026.12.1` to `2026.12.2` and run **`OpenTofu - Fast Change - Dev Auto-Apply`** (`tofu_live_apply`).
2. Because the stack is 100% serverless (Lambda + DynamoDB + S3 + KMS), watch `Init` → `Plan` (resolving Private Vault + AWS Secrets Manager secrets) → `Sentinel-to-OPA Governance Gate` → `Apply` complete in **~30–45 seconds**!
3. Point to the workspace outputs (`ingestor_lambda_arn` / `lambda_function_arn`):
   > *"Because IaCM runs inside native Harness Pipelines, Stage 1 can run OpenTofu to provision or update your AWS Lambda / Batch infrastructure and pass the function ARN directly into Stage 2's application deployment—retiring brittle cross-tool webhook scripts."*

---

## Common TFC Migration Q&A

| Question | Answer |
|---|---|
| **"Do we have to change `hashicorp/aws` to `opentofu/aws` across hundreds of repos?"** | **No.** OpenTofu maps `hashicorp/*` and partner namespaces directly to `registry.opentofu.org`. Zero HCL edits required. |
| **"What if Vault is on a private subnet with an internal corporate CA?"** | `vault_private_k8s` sets `executeOnDelegate: true`, so only your in-VPC Delegate connects to Vault (and honors `CUSTOM_CA_BUNDLE_PATH` when set). Vault is never exposed publicly. |
| **"Do we need one pipeline per workspace?"** | **No.** All four pipelines set `workspace: <+input>`, so one governed pipeline set serves hundreds of workspaces. |
| **"How fast can we migrate state files off TFC?"** | Each workspace is a `terraform state pull` followed by `POST /gateway/iacm/api/.../terraform-backend` (`scripts/migrate-tfc-state.sh`). A shell loop migrates dozens of workspaces in minutes. |

---

## Fallback Path (If AWS or Local Delegate Is Offline)

Acts 0, 1, 2, and 3 work **entirely from pre-seeded execution history, State versions, and Variable Sets** in the Harness UI. If AWS is unreachable during Act 4, walk through the most recent completed `tofu_live_apply` run in history.
