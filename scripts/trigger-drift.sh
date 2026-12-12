#!/usr/bin/env bash
# Modifies a resource tag in AWS so the next OpenTofu drift scan (`tofu_drift`) flags `tofu_aws_app`
# as Drifted with a field-by-field diff.
#   - Fast path (when local AWS CLI is authenticated): runs `aws lambda tag-resource` directly (<1s).
#   - Cloud OIDC fallback (when local AWS SSO is expired): snapshots workspace state, applies an
#     out-of-band `release_label=console-hotfix-drift` change in AWS via `tofu_live_apply`, and
#     restores the baseline state/variable so AWS has drifted ahead of state.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."

if [[ ! -f "${REPO_ROOT}/.env" ]]; then
    echo "ERROR: .env file not found."
    exit 1
fi
source "${REPO_ROOT}/.env"

BASE_URL="${HARNESS_BASE_URL:-https://app.harness.io}"
NAME_PREFIX="${NAME_PREFIX:-tofu-demo}"
ENVIRONMENT="${ENVIRONMENT:-dev}"
FUNC_NAME="${NAME_PREFIX}-${ENVIRONMENT}-ingestor"
IACM_API="${BASE_URL}/iacm/api/orgs/${ORG_ID}/projects/${PROJECT_ID}"
STATE_URL="${BASE_URL}/gateway/iacm/api/orgs/${ORG_ID}/projects/${PROJECT_ID}/workspaces/tofu_aws_app/terraform-backend?accountIdentifier=${HARNESS_ACCOUNT_ID}"

if aws sts get-caller-identity --profile "${AWS_PROFILE:-default}" >/dev/null 2>&1; then
    echo "==> Triggering out-of-band drift via local AWS CLI on Lambda '${FUNC_NAME}'..."
    FUNC_ARN=$(aws lambda get-function \
        --region "${AWS_REGION}" \
        --profile "${AWS_PROFILE:-default}" \
        --function-name "${FUNC_NAME}" \
        --query 'Configuration.FunctionArn' \
        --output text 2>/dev/null || true)

    if [[ -z "${FUNC_ARN}" || "${FUNC_ARN}" == "None" ]]; then
        echo "ERROR: Lambda function '${FUNC_NAME}' not found in ${AWS_REGION}."
        exit 1
    fi

    aws lambda tag-resource \
        --region "${AWS_REGION}" \
        --profile "${AWS_PROFILE:-default}" \
        --resource "${FUNC_ARN}" \
        --tags ReleaseLabel=console-hotfix-drift
    echo "==> Drift injected on ${FUNC_ARN} (ReleaseLabel=console-hotfix-drift)!"
    exit 0
fi

echo "==> Local AWS CLI session not active — injecting real AWS tag drift via Harness OIDC..."
SNAP=$(mktemp)
trap 'rm -f "${SNAP}"' EXIT

curl -sf "${STATE_URL}" -H "x-api-key: ${HARNESS_API_KEY}" -o "${SNAP}"

set_release_label() {
    curl -sf "${IACM_API}/workspaces/tofu_aws_app" \
        -H "x-api-key: ${HARNESS_API_KEY}" -H "Harness-Account: ${HARNESS_ACCOUNT_ID}" \
        | jq --arg rl "$1" '.terraform_variables.release_label.value = $rl' \
        | curl -sf -X PUT "${IACM_API}/workspaces/tofu_aws_app" \
            -H "x-api-key: ${HARNESS_API_KEY}" -H "Harness-Account: ${HARNESS_ACCOUNT_ID}" \
            -H "Content-Type: application/json" -d @- >/dev/null
}

set_release_label "console-hotfix-drift"

EXEC_ID=$(curl -sf -X POST \
    "${BASE_URL}/pipeline/api/pipeline/execute/tofu_live_apply?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}&moduleType=IACM" \
    -H "x-api-key: ${HARNESS_API_KEY}" \
    -H "Content-Type: application/yaml" \
    --data-binary $'pipeline:\n  identifier: tofu_live_apply\n  stages:\n    - stage:\n        identifier: governed_auto_apply\n        type: IACM\n        spec:\n          workspace: tofu_aws_app\n' | jq -r '.data.planExecution.uuid')

echo "    Applying cloud change via tofu_live_apply (${EXEC_ID})..."
elapsed=0
while [[ ${elapsed} -lt 300 ]]; do
    status=$(curl -sf "${BASE_URL}/pipeline/api/pipelines/execution/v2/${EXEC_ID}?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}" \
        -H "x-api-key: ${HARNESS_API_KEY}" | jq -r '.data.pipelineExecutionSummary.status' 2>/dev/null || echo "Unknown")
    case "${status}" in
        Success) break ;;
        Failed|Aborted|Expired|ErrorKnown|Errored)
            set_release_label "2026.12.1"
            echo "ERROR: tofu_live_apply ended with ${status}"
            exit 1 ;;
    esac
    sleep 10
    elapsed=$((elapsed + 10))
done

# Restore baseline variable and bump saved state serial so AWS now has `console-hotfix-drift`
# while workspace state & code expect `2026.12.1`!
set_release_label "2026.12.1"
jq '.serial = ((.serial // 1) + 10)' "${SNAP}" > "${SNAP}.restored"
curl -sf -X POST "${STATE_URL}" \
    -H "x-api-key: ${HARNESS_API_KEY}" \
    -H "Content-Type: application/json" \
    --data-binary "@${SNAP}.restored" >/dev/null
rm -f "${SNAP}.restored"

echo "==> Drift injected in AWS (ReleaseLabel=console-hotfix-drift vs expected 2026.12.1)!"
