#!/usr/bin/env bash
# Populates execution history across both serverless OpenTofu workspaces for the walkthrough:
#   1. Provisions `tofu_aws_app` (Harness-managed state + KMS + DynamoDB + Lambda + external secrets)
#   2. Provisions `tofu_encrypted_state` (S3 + OpenTofu client-side KMS AES-GCM state encryption)
#   3. Seeds a blocked Sentinel-to-OPA violation (DynamoDB PROVISIONED 500/500 + unencrypted) & restores
#   4. Imports a simulated Terraform 1.5.7 TFC state snapshot (`migrate-tfc-state.sh --demo`)
#   5. Injects out-of-band AWS Lambda tag drift and runs `tofu_drift` so the Lambda shows as drifted in the Resources tab
#
# Pass `--auto-approve` to approve the in-stage IaCM plan approval (`IACMApproval`) via the
# IaCM approvals API. Without it, click Approve on the run in the Harness UI.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."

if [[ ! -f "${REPO_ROOT}/.env" ]]; then
    echo "ERROR: .env file not found."
    exit 1
fi
source "${REPO_ROOT}/.env"

AUTO_APPROVE="false"
FROM_STEP=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto-approve) AUTO_APPROVE="true"; shift ;;
        --from-step) FROM_STEP="$2"; shift 2 ;;
        *) shift ;;
    esac
done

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

# An IACMApproval step leaves the pipeline "Running" (the step is AsyncWaiting), so the gate
# is found through the IaCM approvals API, not the pipeline status.
approve_waiting_gate() {
    local exec_id="$1" app_id
    app_id=$(harness_api GET "${IACM_API}/approvals" 2>/dev/null \
        | jq -r --arg e "${exec_id}" '[.[]? | select(.pipeline_execution_id == $e and .status == "pending")][0].id // empty' || true)
    [[ -n "${app_id}" ]] || return 1
    harness_api PUT "${IACM_API}/approvals/${app_id}" -d '{"status":"approved"}' >/dev/null
    echo "       -> AUTO-APPROVED IaCM plan approval (${app_id})"
}

pending_gate() {
    harness_api GET "${IACM_API}/approvals" 2>/dev/null \
        | jq -e --arg e "$1" 'any(.[]?; .pipeline_execution_id == $e and .status == "pending")' >/dev/null
}

# A run that is supposed to fail must fail for the right reason. A transient platform
# error (for example a 408 during plan evaluation) can leave the workspace locked, and
# the next run then fails on the lock, which would otherwise look like the expected result.
expect_failure_reason() {
    local exec_id="$1" pattern="$2" msg
    msg=$(curl -sf \
        "${BASE_URL}/pipeline/api/pipelines/execution/v2/${exec_id}?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}&renderFullBottomGraph=true" \
        -H "x-api-key: ${HARNESS_API_KEY}" | jq -r '.data.pipelineExecutionSummary.status + ": " + ([.data.executionGraph.nodeMap[]?.failureInfo.message // empty | select(. != "")] | first // "")' 2>/dev/null || true)
    if [[ "${msg}" =~ ${pattern} ]]; then
        echo "       -> confirmed: ${msg}"
    else
        echo "ERROR: ${exec_id} did not fail as expected (wanted /${pattern}/, got '${msg}')." >&2
        exit 1
    fi
}

# IaCM has no API to release a workspace lock, so stop early and say how to clear it.
require_unlocked() {
    local lock
    lock=$(harness_api GET "${IACM_API}/workspaces/$1" | jq -c '.lock | select(.id? != null)')
    if [[ -n "${lock}" ]]; then
        echo "ERROR: workspace '$1' is locked (${lock})." >&2
        echo "       Unlock it in the Harness UI (workspace ⋯ menu -> Unlock), then re-run with --from-step ${FROM_STEP}." >&2
        exit 1
    fi
}

wait_for_completion() {
    local exec_id="$1" timeout="${2:-600}" elapsed=0 prompted="" approved=""
    while [[ ${elapsed} -lt ${timeout} ]]; do
        local status
        status=$(curl -sf \
            "${BASE_URL}/pipeline/api/pipelines/execution/v2/${exec_id}?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}" \
            -H "x-api-key: ${HARNESS_API_KEY}" | jq -r '.data.pipelineExecutionSummary.status' 2>/dev/null || echo "Unknown")
        case "${status}" in
            Success) echo "       -> SUCCESS"; return 0 ;;
            Failed|Aborted|Expired|ErrorKnown|Errored|ApprovalRejected) echo "       -> ENDED (${status})"; return 1 ;;
            Running)
                if [[ -z "${approved}" ]] && pending_gate "${exec_id}"; then
                    if [[ "${AUTO_APPROVE}" == "true" ]]; then
                        approve_waiting_gate "${exec_id}" && approved=1
                    elif [[ -z "${prompted}" ]]; then
                        echo "       -> WAITING FOR PLAN APPROVAL (click Approve on the run in the Harness UI)"
                        prompted=1
                    fi
                fi ;;
        esac
        sleep 10
        elapsed=$((elapsed + 10))
    done
    echo "       -> TIMEOUT"
    return 1
}

set_ws1_violation_vars() {
    harness_api GET "${IACM_API}/workspaces/tofu_aws_app" \
        | jq '
            .terraform_variables.dynamodb_billing_mode.value = "PROVISIONED" |
            .terraform_variables.enable_kms_encryption.value = "false" |
            .terraform_variables.cost_center = {"key": "cost_center", "value": "UNTAGGED", "value_type": "string"}
        ' \
        | harness_api PUT "${IACM_API}/workspaces/tofu_aws_app" -d @- >/dev/null
}

restore_ws1_clean_vars() {
    harness_api GET "${IACM_API}/workspaces/tofu_aws_app" \
        | jq '
            .terraform_variables.dynamodb_billing_mode.value = "PAY_PER_REQUEST" |
            .terraform_variables.enable_kms_encryption.value = "true" |
            del(.terraform_variables.cost_center)
        ' \
        | harness_api PUT "${IACM_API}/workspaces/tofu_aws_app" -d @- >/dev/null
}

echo "==> Seeding TFC -> Harness IaCM + OpenTofu demo history (project: ${PROJECT_ID}, auto_approve: ${AUTO_APPROVE})"
echo ""

# Only check the workspaces the remaining steps run on. A workspace with a run
# in progress (e.g. waiting for approval) is locked, and that is fine if no
# remaining step touches it.
require_unlocked tofu_aws_app
if [[ "${FROM_STEP}" -le 2 ]]; then
    require_unlocked tofu_encrypted_state
fi

if [[ "${FROM_STEP}" -le 1 ]]; then
    echo "[1/5] Provisioning Workspace 1: tofu_aws_app (Serverless Core Stack)..."
    EXEC_ID=$(execute_for_workspace "tofu_provision" "opentofu_provision" "tofu_aws_app")
    echo "       Execution: ${EXEC_ID}"
    wait_for_completion "${EXEC_ID}" 1200
    echo ""
fi

if [[ "${FROM_STEP}" -le 2 ]]; then
    echo "[2/5] Provisioning Workspace 2: tofu_encrypted_state (S3 + OpenTofu client-side KMS encryption)..."
    EXEC_ID=$(execute_for_workspace "tofu_provision" "opentofu_provision" "tofu_encrypted_state")
    echo "       Execution: ${EXEC_ID}"
    wait_for_completion "${EXEC_ID}" 1200
    echo ""
fi

if [[ "${FROM_STEP}" -le 3 ]]; then
    echo "[3/5] Seeding blocked Sentinel-to-OPA run (PROVISIONED 500/500 + unencrypted + invalid CostCenter)..."
    set_ws1_violation_vars
    EXEC_ID=$(execute_for_workspace "tofu_provision" "opentofu_provision" "tofu_aws_app")
    echo "       Execution: ${EXEC_ID} (expected to FAIL at the Plan step: native OPA policy set denies it)"
    wait_for_completion "${EXEC_ID}" 300 || true
    expect_failure_reason "${EXEC_ID}" "^Failed: OPA policy evaluation failed"
    restore_ws1_clean_vars
    echo "       Restored clean variables (PAY_PER_REQUEST, enable_kms_encryption=true, CostCenter from Variable Set)"
    echo ""
fi

if [[ "${FROM_STEP}" -le 4 ]]; then
    echo "[4/5] Seeding TFC state migration version in State tab..."
    "${SCRIPT_DIR}/migrate-tfc-state.sh" --demo
    echo ""
fi

if [[ "${FROM_STEP}" -le 5 ]]; then
    echo "[5/5] Injecting out-of-band AWS Lambda tag drift & running drift scan..."
    "${SCRIPT_DIR}/trigger-drift.sh"
    EXEC_ID=$(execute_for_workspace "tofu_drift" "detect_drift" "tofu_aws_app")
    echo "       Drift scan execution: ${EXEC_ID} (expected to end Failed = Drift Detected)"
    wait_for_completion "${EXEC_ID}" 300 || true
    expect_failure_reason "${EXEC_ID}" "^Failed: Infrastructure drift detected"
fi

echo ""
echo "==> Demo history seeded! You are ready to present."
