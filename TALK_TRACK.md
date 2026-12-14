# Talk Track: Migrating from HCP Terraform (TFC) to Harness IaCM + OpenTofu

## Audience & Mindset

This demo is designed for **SREs and Infrastructure Engineers who use Terraform Cloud (HCP Terraform) every day and have been tasked with migrating quickly**. Some are new to Harness; others may already run IaCM for another cloud and want to see the AWS path.

They are focused on six practical engineering questions:
1. *"Do we have to rewrite our `.tf` files, modules, or provider blocks (`hashicorp/aws`, observability providers, etc.) for OpenTofu?"* (**No.**)
2. *"How do we pull existing `.tfstate` files out of TFC and into Harness without disrupting live AWS workloads—and how is state encrypted?"*
3. *"How do we connect to a **private HashiCorp Vault** (inside a VPC) or **AWS Secrets Manager** and replace TFC Variable Sets?"*
4. *"How do TFC Organizations, Projects, Workspaces, Agents, Private Module Registry, and Sentinel policies map to Harness?"*
5. *"Can a team bypass our guardrails, and does the approver approve exactly what gets applied?"*
6. *"How does infrastructure provisioning hand off cleanly to serverless / batch deployment pipelines?"*

> **Presenter Rule:** Lead with **reassurance**, not disruption. Every TFC concept has a direct counterpart in Harness IaCM—and OpenTofu adds variables inside backend blocks and native client-side KMS state encryption. The Terraform CLI has neither; HCP Terraform offers customer-key encryption only as HYOK on its Premium tier.

> **Supply-chain caution:** If the audience is worried about *which* OpenTofu and provider versions their runners can download (e.g. after a vendor security incident), do **not** pitch "providers resolve automatically from the public registry" as a feature, and do **not** pitch plan-time OPA as the control for it (plan policies run after `init` has already downloaded providers). The controls for that are a Workspace **On Save** policy that pins the OpenTofu version (this demo's `tofu_workspace_governance` shows the pattern) and a hardened IaCM plugin image with a provider mirror and no direct installs, rolled out centrally. Pair this demo with that one.

---

## Before You Start (2-Minute Prep)

1. Check what `setup.sh` set up. It prints `runtime: k8s` or `runtime: cloud` at the end, and step 3 prints whether `vault_observability_key` points at `vault_private_k8s` or AWS Secrets Manager:
   - **Cluster up (Private Vault):** Confirm the Vault pod is `Running` in the runner namespace, and that your delegate is `Running` (it may live in its own namespace, e.g. `harness-delegate-ng`):
     ```bash
     kubectl -n harness-ci get pods,svc
     kubectl get pods -A | grep -i delegate
     ```
     *(Notice `service/vault-private` is `ClusterIP` with `EXTERNAL-IP: <none>`—you will show this live in Act 2.)* Private Vault needs `runtime: k8s`: runs execute on a runner inside the cluster, where the Vault secret resolves. A Harness Cloud runner can't resolve a Delegate-only secret (it gets an unresolved placeholder), so with `runtime: cloud` `setup.sh` backs the secret with AWS Secrets Manager instead.
   - **Turn off any TLS-inspecting proxy (corporate SSL inspection) before the demo.** A laptop k8s runner downloads OpenTofu at Init, and behind the proxy that fails with `x509: certificate signed by unknown authority`. `setup.sh` warns when it detects this (see `docs/SETUP.md`).
   - **Cluster down:** No Vault pod is deployed; `observability_api_key` is backed by AWS Secrets Manager instead. Skip the `kubectl` part of Act 2 and talk to the Delegate architecture instead.
2. Run `./scripts/preflight.sh` — checks `tofu`, `aws`, `kubectl`, the dedicated project (`iacm_opentofu`), workspaces (`tofu_aws_app`, `tofu_encrypted_state`), Variable Set (`platform_shared_secrets`), and secret manager connectors.
3. Open Harness UI → your Organization → Project **`IaCM OpenTofu Demo` (`iacm_opentofu`)** → **Infrastructure as Code Management**.
4. Confirm in **`tofu_aws_app`** (`OpenTofu - Serverless Core Stack (Harness State)`):
   - Latest provision succeeded (KMS + encrypted S3 + DynamoDB `PAY_PER_REQUEST` + Lambda ingestor, ~$1/mo baseline)
   - Pre-seeded **failed** run exists (`PROVISIONED` 500 RCU / 500 WCU + DynamoDB SSE disabled + `CostCenter=UNTAGGED`, denied by the native policy set `tofu_plan_governance`)
   - **State** tab shows multiple versions (from `migrate-tfc-state.sh --demo`)
   - **Resources** tab marks `aws_lambda_function.ingestor` as drifted (`ReleaseLabel` tag is `console-hotfix-drift` in AWS)
   - Workspace status shows **Drifted** right after the seeding drift scan (it can read **Apply needed** instead if another plan has run since). Either is expected: it's the seeded drift (code and live infrastructure differ). If it shows **Active**, the drift is gone; re-seed it with `./scripts/seed-history.sh --from-step 5`. Don't run `tofu_provision` on this workspace during prep, or it applies the drift away.
   - `release_label` is `2026.12.1` (Act 4 changes it; set it back after each demo)
5. Confirm in **`tofu_encrypted_state`** (`OpenTofu - Serverless Dispatcher (S3 + KMS State)`):
   - Provision succeeded (`aws_lambda_function.dispatcher` deployed with BYO S3 + AWS KMS client-side `encryption {}`).
   - Workspace status shows **Active** (no seeded drift here).
6. **Approve one run in the UI.** Approvals made through the API (`seed-history.sh --auto-approve`) record no approver, so those runs show a blank "approved by". Run **`tofu_provision`** on **`tofu_encrypted_state`** and click **Approve** yourself; Act 3 shows that run. The plan shows no changes, and the approval still waits for you. Use `tofu_encrypted_state`, not `tofu_aws_app`: applying `tofu_aws_app` would revert the seeded drift.

---

## Act 0: The 2-Minute "TFC → Harness Rosetta Stone" (Calm the Panic)

Start on **IaCM → Workspaces** inside project `iacm_opentofu`.

> *"Before we click into a run, here is the 60-second mental map—because almost everything you use in TFC has a direct counterpart."*

Walk the top breadcrumb (`Account` → `Organization` → `Project: IaCM OpenTofu Demo` → `Workspaces`):
- **TFC Organization** → **Harness Organization** (isolated admin & RBAC boundary per business unit).
- **TFC Project** → **Harness Project** (`iacm_opentofu` — groups related workspaces, pipelines, and connectors).
- **TFC Workspace** → **Harness IaCM Workspace** — exact same rule: **one workspace = one isolated OpenTofu state file**.
- **Granular RBAC (separation of duties):** Running plans and applies is **Pipeline Execute**. **Approving** a plan is a separate workspace permission (`iac_workspace_approve`), and downloading raw state is another (`iac_workspace_accessstate`). So engineers can run the governed pipelines while a different group approves, and nobody needs raw `.tfstate` access.

---

## Act 1: Unchanged HCL, State Migration & Encrypted State (6 Min)

### 1. Zero-Rewrite OpenTofu Compatibility
Click into **`OpenTofu - Serverless Core Stack (Harness State)` (`tofu_aws_app`)** → **Configuration**.
- Point to **Provisioner: `OpenTofu 1.13.11`**. This is the engine and exact version Harness runs for this workspace. The platform team sets it on the workspace; the repo doesn't choose it.
- Show `terraform/app-stack/versions.tf`. The point: **the code is plain, Terraform-compatible HCL, but when *we* run it, it's evaluated by the OpenTofu version pinned on the workspace, whatever this file says.**
  > *"This is ordinary Terraform-compatible code. `required_providers` still says `source = \"hashicorp/aws\"`, pinned to an exact version, and your `.tf` files stay `.tf`. Now look at `required_version = \">= 1.8.0\"`. That's only a constraint: the oldest version this code says it can run on. It doesn't pick the engine. When Harness runs this workspace, it always uses the version pinned on the workspace, OpenTofu 1.13.11, no matter what else this line would allow. If a repo's constraint ever excluded that version, the run would stop with an 'Unsupported OpenTofu Core version' error; it would never quietly switch versions. So the code stays portable, and the platform team decides what actually evaluates it. Existing Terraform 1.5+ state migrates straight in without recreating a single resource. Where provider binaries come from is the same kind of decision, made once on the platform, for example a runner image with an approved provider mirror, not repo by repo."*
- *Accuracy note:* the Workspace On Save policy (Act 3, `workspace-opentofu-only.rego`) enforces **OpenTofu as the engine** on every `tofu_` workspace. It doesn't check the version number, so don't say the policy pins 1.13.11.

### 2. Pulling State from TFC & Zero-Diff Import
Click the **State** tab on `tofu_aws_app`.
- Show the version history and click **Compare / Diff** between state revisions:
  > *"Migrating state out of TFC is two commands: `terraform state pull > terraform.tfstate`, followed by a single `POST` to this workspace's `/terraform-backend` endpoint (`scripts/migrate-tfc-state.sh <ws> terraform.tfstate`)—or `tofu init -migrate-state` using the snippet on the **CLI Integration** tab. Then you run an OpenTofu plan and verify **`0 to add, 0 to change, 0 to destroy`** before cutting over."*
- *Presenter note:* the seeded state version comes from `migrate-tfc-state.sh --demo`, which re-uploads the workspace's current state labeled as Terraform `1.5.7` to simulate an import. Say "this is what an imported version looks like", not "we just migrated this from TFC".

### 3. Encrypted State — Two Enterprise Patterns
Contrast the two workspaces side by side:
1. **Path A — Harness-Managed Encrypted State (`tofu_aws_app`):**
   > *"Fastest TFC off-ramp: delete your `cloud {}` block, commit no `backend` block at all, and import state. Harness stores the state encrypted at rest, serves it over TLS, handles state locking automatically, and gives you version history right in the UI."*
2. **Path B — Customer AWS S3 + KMS Client-Side Encryption (`tofu_encrypted_state`):**
   Open **`OpenTofu - Serverless Dispatcher (S3 + KMS State)`** and show `terraform/encrypted-s3-state/versions.tf`:
   > *"If security wants state inside your own AWS account encrypted with your own KMS key, OpenTofu gives you two things the open-source Terraform CLI doesn't. First, look at `backend \"s3\"`: `bucket = var.state_bucket`—variables right inside the backend block. Second, look at `encryption {}`: OpenTofu encrypts the **state** and the **plan** client-side with AES-GCM and your AWS KMS key *before* a single byte leaves your runner. An S3 admin reading the raw object only sees ciphertext—yet Harness still renders your **Resources** tab, cost estimates, and drift. Locking uses a native S3 lockfile (`use_lockfile = true`), so there's no DynamoDB lock table to run."*
   - *If asked about the `unencrypted` fallback:* every write is encrypted; the fallback only lets OpenTofu **read** plaintext state. It exists so an unencrypted TFC state file can be migrated in, and because Harness's post-apply sync reads the state after `tofu state pull` has decrypted it. Be straightforward that this is a deliberate trade-off.
   - *If asked "doesn't HCP Terraform have this?":* yes, as **Hold Your Own Key (HYOK)**: customer KMS keys, runs on HCP Terraform agents, **Premium tier only**. Don't call ours "better" on secrecy; HYOK keeps only a redacted copy in HCP Terraform, and we haven't confirmed what IaCM keeps from its post-apply sync. Win on these points instead:
     > *"With HashiCorp it's a Premium feature of their SaaS. In OpenTofu it's part of the open-source language: your key, your bucket, any backend, any runner. If you ever change platforms, the encryption goes with your code. Encrypting your own state should be table stakes, not an upsell."*

### 4. Cross-Workspace State Sharing (Without Single-State Lock Collisions)
Point to `data "aws_ssm_parameter" "foundation"` and `data "terraform_remote_state" "foundation"` in `terraform/encrypted-s3-state/main.tf`:
> *"Teams often ask whether multiple workspaces should share a single `.tfstate` file. Don't point multiple workspaces at one writable state file—you'll hit lock contention and false drift. Instead, keep one state file per workspace and share outputs read-only—either via `data \"terraform_remote_state\"` against Harness's HTTP backend (just like `tfe_outputs` in TFC) or via KMS-encrypted SSM parameters, which is how `tofu_encrypted_state` consumes the KMS key and DynamoDB table from `tofu_aws_app`."*

---

## Act 2: Private Vault, AWS Secrets Manager, Runners & Scale (6 Min)

### 1. Runners = Harness Delegate Inside Your Private Network
*(Cluster up)* Show your terminal briefly:
```bash
kubectl -n harness-ci get pods,svc
```
Point to `service/vault-private` (`TYPE: ClusterIP`, `EXTERNAL-IP: <none>`). `harness-ci` is the runner namespace: it holds Vault and the per-run build pods. The delegate may run in its own namespace; show it with `kubectl get pods -A | grep -i delegate` if asked:
> *"In TFC you ran TFC Agents for private network access. In Harness, that's the **Harness Delegate** running in your VPC. Notice `vault-private` in the same cluster: it's `ClusterIP` only—zero public IP, unreachable from the internet or Harness SaaS. Only the Delegate inside the cluster can reach it. The pipeline runs themselves execute on a Kubernetes runner in this cluster, so the Vault secret never leaves your network, and you control the image, CA certs, CPU/memory, and IAM role. Workloads that only need public endpoints can run on Harness Cloud runners instead."*

*(Optional, k8s runtime)* During any pipeline run, run `kubectl -n harness-ci get pods -w` (or open k9s on that namespace) next to the execution view. A `harnessci-<stage>-<id>` pod appears with one container per step (git clone, `tofu init`, `tofu plan`/`apply`) and is deleted when the stage ends:
> *"Every run gets a fresh, single-use pod inside your cluster, and it's gone when the stage finishes. There are no long-lived runners sitting around holding credentials, and this is the same pod that can reach the private Vault."*

### 2. Replacing TFC Variable Sets with Private Vault + AWS Secrets Manager
Open **IaCM Settings → Variable Sets → `Platform Shared Secrets & Tags` (`platform_shared_secrets`)**:
- Point out the variables and secret references:
  - `cost_center = CC-1042` & `observability_endpoint` (shared organization config)
  - `observability_api_key` → **`vault_private_k8s`** on the k8s runtime with the cluster up (fetched at runtime from Private Vault `secret/platform/observability#api_key` inside the cluster, on the k8s runtime), otherwise AWS Secrets Manager
  - `partner_webhook_secret` → **`aws_secrets_manager`** (fetched via **AWS OIDC** `sts:AssumeRoleWithWebIdentity`—zero static AWS keys)
> *"Define shared credentials once in an **IaCM Variable Set** at Org or Project scope, back them with **Private Vault** or **AWS Secrets Manager**, and attach the set to hundreds of workspaces. Harness doesn't store the secret value—it's resolved at runtime and masked in logs."*

### 3. Enterprise Modules & Consistent Workspaces
- Point to `module "core_service"` (`modules/encrypted-service`) and **IaCM → Module Registry**:
  > *"Internal wrapper modules register in Harness's **Private Module Registry** from Git tags (`v1.0.0`, `v1.1.0`), so teams consume approved, versioned modules instead of pulling them from the internet."*
  - *Presenter note:* `setup.sh` does not register the module. Register `modules/encrypted-service` from this repo before the demo if you want to show it in the registry, and copy the module's `source` string from its registry page (the format is account-specific).
- **Workspace defaults at scale:** IaCM **Workspace Templates** give migrated workspaces the same starting configuration (provisioner and version, connector, variables). A template is a starting point; the thing that *enforces* the OpenTofu version is the Workspace On Save policy in Act 3.

---

## Act 3: Sentinel → OPA, Cost Visibility & Drift Detection (5 Min)

### 1. Side-by-Side Sentinel to OPA Translation
Show `policies/sentinel-originals/require-kms-encryption.sentinel` next to `policies/require-encryption.rego` (and `docs/TFC_MIGRATION_PLAYBOOK.md`):
> *"Sentinel is proprietary; Harness uses **Open Policy Agent (OPA)**, the CNCF standard. Both evaluate the same `resource_changes` JSON from `tofu show -json`, so translating a Sentinel rule to Rego is typically 15 lines of code."*

### 2. Guardrails No Pipeline Can Skip
Open **Project Settings → Policies → Policy Sets**:
- **`tofu_plan_governance`** — entity **Terraform Plan**, event **After Terraform Plan**: cost & sizing, encryption, mandatory tags.
- **`tofu_workspace_governance`** — entity **Workspace**, event **On Save**: workspaces must use OpenTofu.
> *"These aren't steps in a pipeline. Harness evaluates them on every plan and every workspace save in this project, whichever pipeline runs, so a team can't bypass governance by copying a pipeline and deleting a step. Like TFC's mandatory policy sets."*

### 3. The Blocked Execution
Open **`tofu_aws_app` → Executions** and click into the **Failed** `tofu_provision` run:
- Show that the run stopped at the **Plan** step (`OPA policy evaluation failed`), and that the approval and apply were skipped: nobody was paged to approve a plan that couldn't pass.
- Read the deny messages from the Plan step log (or **Project Settings → Policies → Evaluations**, the `terraformPlan` / `afterTerraformPlan` evaluation marked error):
  - `⛔ BLOCKED [Cost & Sizing]: DynamoDB table aws_dynamodb_table.events uses 'PROVISIONED' billing mode (500 RCU / 500 WCU). Non-prod tables must use 'PAY_PER_REQUEST'.`
  - `⛔ BLOCKED [Encryption]: DynamoDB table aws_dynamodb_table.events must enable KMS server_side_encryption.`
  - `⛔ BLOCKED [Tagging]: ... CostCenter 'UNTAGGED' must match format 'CC-XXXX'` (one per tagged resource)
> *"Caught right after the plan—before an approver is paged and before a dollar is spent."*
- *Cost note:* a denied plan stops before Infracost runs, so this run has **no cost estimate**. Don't promise one. Show Infracost on a **Succeeded** run's Plan step instead (the stack is about `$1/mo`). For the dollar figure, Infracost prices this blocked change (DynamoDB `PROVISIONED` 500 RCU / 500 WCU) at about **+$306/mo**: *"That's the bill the policy just prevented."*
- *Accuracy note:* DynamoDB is always encrypted at rest. The violation is that the table isn't using a KMS key (SSE disabled means it falls back to an AWS-owned key), not that it's "unencrypted".
- **Live Workspace On Save demo (optional, 20 seconds):** in `tofu_aws_app` → **Configuration**, change the provisioner to Terraform and click Save. The save is denied with `Workspace 'tofu_aws_app' uses provisioner 'terraform'. New workspaces must use 'opentofu'.` Discard the change.

### 4. Approve Exactly What Gets Applied & Out-of-Band Drift
- Open **`tofu_encrypted_state`** → the **Succeeded** `tofu_provision` run you approved in the UI (prep step 6) → open the **Approve OpenTofu Plan** step: who approved, when, and the plan they reviewed. Then show the **Refresh State** step after Apply: a refresh-only apply that updates state and never changes infrastructure, so the next drift scan is clean.
  > *"Plan, approval, and apply run in one stage, and the Apply step applies the saved plan file the approver reviewed. Nothing is re-planned after approval, so what's applied is exactly what was approved."*
- Return to **`tofu_aws_app`**. The workspace status says **Drifted**: the workspace-level signal that code and live infrastructure differ. Open the **Resources** tab and click **`aws_lambda_function.ingestor`**, the one resource marked as drifted (the other 16 are unchanged), to show its drifted `tags` / `tags_all` (highlighted in orange):
  > *"Someone changed the `ReleaseLabel` tag on our ingestor Lambda to `console-hotfix-drift` in the AWS console. Harness's drift detection caught it and displays a field-by-field expected-vs-actual diff."*

---

## Act 4: Live Serverless OpenTofu Run & CD Handoff (3 Min)

1. In **`tofu_aws_app` → Connectors & Variables**, update `release_label` from `2026.12.1` to `2026.12.2` and run **`OpenTofu - Fast Change - Dev Auto-Apply`** (`tofu_live_apply`).
2. Because the stack is 100% serverless (Lambda + DynamoDB + S3 + KMS), watch `Init` → `Plan` (secrets resolved, policy set evaluated automatically) → `Apply` → `Refresh State` finish in **about 2.5 minutes** on the k8s runner (about 1.5–2 minutes on Harness Cloud runners; each step takes about 15–20 seconds, plus runner pod startup). Fill the time with the CD handoff below.
   - In the Plan output, point out that the Lambda's `ReleaseLabel` goes `console-hotfix-drift -> 2026.12.2`: *"The next governed apply also fixes the console hotfix. Code is the source of truth again."*
3. Point to the workspace outputs (`ingestor_lambda_arn` / `lambda_function_arn`):
   > *"Because IaCM runs inside native Harness Pipelines, Stage 1 can run OpenTofu to provision or update your AWS Lambda / Batch infrastructure and pass the function ARN directly into Stage 2's application deployment—retiring brittle cross-tool webhook scripts."*
4. **After the demo, reset for the next session** (about 4 minutes):
   1. Set `release_label` back to `2026.12.1` and run `tofu_live_apply` again, so the Lambda's tag really is `2026.12.1`. If you skip this, the next session's drift reads `2026.12.2 -> console-hotfix-drift`.
   2. Run `./scripts/seed-history.sh --from-step 5 --auto-approve` to re-inject the drift and run the scan.

---

## Common TFC Migration Q&A

| Question | Answer |
|---|---|
| **"Do we have to change `hashicorp/aws` to `opentofu/aws` across hundreds of repos?"** | **No.** OpenTofu keeps the `hashicorp/*` provider addresses. Zero HCL edits required. |
| **"How do we control which OpenTofu and provider versions runners can use?"** | Pin the OpenTofu version with a Workspace **On Save** policy, and serve providers from a mirror baked into a hardened IaCM plugin image (no direct installs), rolled out centrally. Plan-time OPA isn't the control here: it runs after `init` has already downloaded providers. |
| **"Can a team skip the policies with their own pipeline?"** | **No.** The policy sets are attached to the Terraform Plan and Workspace entities, not to a pipeline step, so every plan and every workspace save in scope is evaluated. |
| **"Is what gets applied the same as what was approved?"** | **Yes**, when plan, approval, and apply are in the same IaCM stage (as in `tofu_provision`): Apply uses the saved plan file. Don't split apply into a later stage—it would re-plan. |
| **"Doesn't the Refresh State step hide drift?"** | **No.** It runs seconds after your own approved apply and only records attributes that apply itself just set (e.g. an S3 bucket's versioning, set by a separate resource). It never changes infrastructure. Out-of-band changes made later are caught by the scheduled `tofu_drift` scan, as the seeded Lambda tag drift shows. |
| **"What if Vault is on a private subnet with an internal corporate CA?"** | `vault_private_k8s` sets `executeOnDelegate: true`, so only your in-VPC Delegate connects to Vault. Vault is never exposed publicly. For an internal CA, add it to the Delegate's trust store (custom Delegate image or mounted certs). `CUSTOM_CA_BUNDLE_PATH` in this repo only sets CA env vars for the pipeline runner, not the Delegate. |
| **"Do we need one pipeline per workspace?"** | **No.** All four pipelines set `workspace: <+input>`, so one governed pipeline set serves hundreds of workspaces. |
| **"How fast can we migrate state files off TFC?"** | Each workspace is a `terraform state pull` followed by `POST /gateway/iacm/api/.../terraform-backend` (`scripts/migrate-tfc-state.sh`). A shell loop migrates dozens of workspaces in minutes. |

---

## Fallback Path (If AWS or Local Delegate Is Offline)

Acts 0, 1, 2, and 3 work **entirely from pre-seeded execution history, State versions, and Variable Sets** in the Harness UI. If AWS is unreachable during Act 4, walk through the most recent completed `tofu_live_apply` run in history.

## If a Live Run Fails Mid-Demo

- **Init fails with `unable to download Tofu installer ... x509: certificate signed by unknown authority`:** a TLS-inspecting proxy is on. Turn it off and re-run.
- **`Request Timeout` (408) or `Failed to evaluate plan` during Plan:** a transient platform error. Re-run the pipeline.
- **The re-run fails at Init or Plan with a lock error:** the failed run left the workspace locked. Open the workspace, choose **⋯ → Unlock** (next to **Check for Drift**), then re-run. The IaCM API has no unlock call, so this is UI-only. Say so plainly if it happens: "That's the state lock doing its job. A failed run never leaves two writers on one state."
- `seed-history.sh` checks both workspaces for a lock before it starts, and checks that each expected failure (the OPA deny and the drift scan) failed for the *right* reason, so a lock or timeout can't pass for a seeded failure.
