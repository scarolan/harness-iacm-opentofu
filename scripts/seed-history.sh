#!/usr/bin/env bash
# Populates execution history across both serverless OpenTofu workspaces for the walkthrough:
#   1. Provisions `tofu_aws_app` (Harness-managed state + KMS + DynamoDB + Lambda + Vault/ASM secrets)
#   2. Provisions `tofu_encrypted_state` (S3 + OpenTofu client-side KMS AES-GCM state encryption)
#   3. Seeds a blocked Sentinel-to-OPA violation (DynamoDB PROVISIONED 500/500 + unencrypted) & restores
#   4. Imports a simulated Terraform 1.5.7 TFC state snapshot (`migrate-tfc-state.sh --demo`)
#   5. Injects out-of-band AWS Lambda tag drift and runs `tofu_drift` so the Drift badge is live
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."

if [[ ! -f "${REPO_ROOT}/.env" ]]; then
    echo "ERROR: .env file not found."
    exit 1
fi
source "${REPO_ROOT}/.env"

BASE_URL="${HARNESS_BASE_URL:-https://app.harness.io}"
IACM_API="${BASE_URL}/iacm/api/orgs/${ORG_ID}/projects/${PROJECT_ID}"

harness_api() {
    local method="$1" url="$2"
    shift 2
    curl -sf -X "${method}" "${url}" \
        -H "x-api-key: ${HARNESS_API_KEY}" \
        -H "Harness-Account: ${HARNESS_ACCOUNT_ID}" \
        -H "Content-Type: application/json" \
        "$@"
}

execute_for_workspace() {
    local pipeline_id="$1" stage_id="$2" workspace_id="$3"
    local tmp uuid
    tmp=$(mktemp)
    cat > "${tmp}" <<EOF
pipeline:
  identifier: ${pipeline_id}
  stages:
    - stage:
        identifier: ${stage_id}
        type: IACM
        spec:
          workspace: ${workspace_id}
EOF
    uuid=$(curl -sf -X POST \
        "${BASE_URL}/pipeline/api/pipeline/execute/${pipeline_id}?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}&moduleType=IACM" \
        -H "x-api-key: ${HARNESS_API_KEY}" \
        -H "Content-Type: application/yaml" \
        --data-binary "@${tmp}" | jq -r '.data.planExecution.uuid')
    rm -f "${tmp}"
    echo "${uuid}"
}

wait_for_completion() {
    local exec_id="$1" timeout="${2:-600}" elapsed=0 prompted=""
    while [[ ${elapsed} -lt ${timeout} ]]; do
        local status
        status=$(curl -sf \
            "${BASE_URL}/pipeline/api/pipelines/execution/v2/${exec_id}?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}" \
            -H "x-api-key: ${HARNESS_API_KEY}" | jq -r '.data.pipelineExecutionSummary.status' 2>/dev/null || echo "Unknown")
        case "${status}" in
            Success) echo "       -> SUCCESS"; return 0 ;;
            Failed|Aborted|Expired|ErrorKnown|Errored|ApprovalRejected) echo "       -> ENDED (${status})"; return 1 ;;
            ApprovalWaiting)
                [[ -z "${prompted}" ]] && echo "       -> WAITING FOR APPROVAL (click Approve in Harness UI)"
                prompted=1 ;;
        esac
        sleep 10
        elapsed=$((elapsed + 10))
    done
    echo "       -> TIMEOUT"
    return 1
}

set_ws1_vars() {
    local bmode="$1" enc="$2"
    harness_api GET "${IACM_API}/workspaces/tofu_aws_app" \
        | jq --arg bm "${bmode}" --arg enc "${enc}" '
            .terraform_variables.dynamodb_billing_mode.value = $bm |
            .terraform_variables.enable_kms_encryption.value = $enc
        ' \
        | harness_api PUT "${IACM_API}/workspaces/tofu_aws_app" -d @- >/dev/null
}

echo "==> Seeding TFC -> Harness IaCM + OpenTofu demo history (project: ${PROJECT_ID})"
echo ""

echo "[1/5] Provisioning Workspace 1: tofu_aws_app (Serverless Core Stack, ~30s apply)..."
EXEC_ID=$(execute_for_workspace "tofu_provision" "opentofu_plan" "tofu_aws_app")
echo "       Execution: ${EXEC_ID}"
wait_for_completion "${EXEC_ID}" 1200

echo ""
echo "[2/5] Provisioning Workspace 2: tofu_encrypted_state (S3 + OpenTofu client-side KMS encryption)..."
EXEC_ID=$(execute_for_workspace "tofu_provision" "opentofu_plan" "tofu_encrypted_state")
echo "       Execution: ${EXEC_ID}"
wait_for_completion "${EXEC_ID}" 1200 || true

echo ""
echo "[3/5] Seeding blocked Sentinel-to-OPA run (PROVISIONED 500/500 + unencrypted DynamoDB)..."
set_ws1_vars "PROVISIONED" "false"
EXEC_ID=$(execute_for_workspace "tofu_provision" "opentofu_plan" "tofu_aws_app")
echo "       Execution: ${EXEC_ID} (expected to FAIL at Sentinel-to-OPA Governance Gate)"
wait_for_completion "${EXEC_ID}" 300 || true
set_ws1_vars "PAY_PER_REQUEST" "true"
echo "       Restored clean variables (PAY_PER_REQUEST, enable_kms_encryption=true)"

echo ""
echo "[4/5] Seeding TFC state migration version in State tab..."
"${SCRIPT_DIR}/migrate-tfc-state.sh" --demo || true

echo ""
echo "[5/5] Injecting out-of-band AWS Lambda tag drift & running drift scan..."
"${SCRIPT_DIR}/trigger-drift.sh"
EXEC_ID=$(execute_for_workspace "tofu_drift" "detect_drift" "tofu_aws_app")
echo "       Drift scan execution: ${EXEC_ID} (expected to end Failed = Drift Detected)"
wait_for_completion "${EXEC_ID}" 300 || true

echo ""
echo "==> Demo history seeded! You are ready to present."
