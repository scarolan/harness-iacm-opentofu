#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."

if [[ ! -f "${REPO_ROOT}/.env" ]]; then
    echo "ERROR: .env file not found. Copy .env.example to .env and fill in values."
    exit 1
fi
source "${REPO_ROOT}/.env"

BASE_URL="${HARNESS_BASE_URL:-https://app.harness.io}"
K8S_NAMESPACE="${K8S_NAMESPACE:-harness-ci}"
IACM_API="${BASE_URL}/iacm/api/orgs/${ORG_ID}/projects/${PROJECT_ID}"
NG_API="${BASE_URL}/ng/api"

PASS=0
FAIL=0
WARN=0

check() {
    local desc="$1"; shift
    if "$@" &>/dev/null; then
        echo "  [PASS] ${desc}"
        PASS=$((PASS + 1))
    else
        echo "  [FAIL] ${desc}"
        FAIL=$((FAIL + 1))
    fi
}

warn_check() {
    local desc="$1"; shift
    if "$@" &>/dev/null; then
        echo "  [PASS] ${desc}"
        PASS=$((PASS + 1))
    else
        echo "  [WARN] ${desc}"
        WARN=$((WARN + 1))
    fi
}

echo "==> Preflight checks for Harness IaCM + OpenTofu (TFC Migration Demo)"
echo ""

check "jq installed" which jq
check "OpenTofu CLI installed" which tofu
check "AWS CLI installed" which aws
check "Harness API token valid (org: ${ORG_ID})" \
    curl -sf "${NG_API}/organizations/${ORG_ID}?accountIdentifier=${HARNESS_ACCOUNT_ID}" \
    -H "x-api-key: ${HARNESS_API_KEY}"
warn_check "Harness CLI installed" which harness
warn_check "AWS CLI credentials active (profile: ${AWS_PROFILE:-default})" \
    aws sts get-caller-identity --profile "${AWS_PROFILE:-default}"
warn_check "Kubernetes cluster reachable (namespace: ${K8S_NAMESPACE})" \
    kubectl get ns "${K8S_NAMESPACE}"

echo ""
echo "==> Demo entity checks in project '${PROJECT_ID}' (expected to warn before setup.sh)"
echo ""

check_ws() {
    curl -sf "${IACM_API}/workspaces/$1" \
        -H "x-api-key: ${HARNESS_API_KEY}" \
        -H "Harness-Account: ${HARNESS_ACCOUNT_ID}" >/dev/null
}

check_conn() {
    curl -sf "${NG_API}/connectors/$1?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}" \
        -H "x-api-key: ${HARNESS_API_KEY}" >/dev/null
}

warn_check "Dedicated project '${PROJECT_ID}' exists" \
    curl -sf "${NG_API}/projects/${PROJECT_ID}?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}" \
    -H "x-api-key: ${HARNESS_API_KEY}"
warn_check "Workspace 'tofu_aws_app' (Harness-managed encrypted state)" check_ws tofu_aws_app
warn_check "Workspace 'tofu_encrypted_state' (BYO S3 + KMS client-encrypted state)" check_ws tofu_encrypted_state
warn_check "Variable Set 'platform_shared_secrets'" \
    curl -sf "${IACM_API}/variable-set/platform_shared_secrets" \
    -H "x-api-key: ${HARNESS_API_KEY}" -H "Harness-Account: ${HARNESS_ACCOUNT_ID}"
warn_check "Connector 'vault_private_k8s' (Private Vault via Delegate)" check_conn vault_private_k8s
warn_check "Connector 'aws_secrets_manager' (AWS Secrets Manager OIDC)" check_conn aws_secrets_manager
warn_check "Private Vault pod running in ${K8S_NAMESPACE}" \
    kubectl -n "${K8S_NAMESPACE}" get deploy vault-private

echo ""
echo "==> Summary: ${PASS} passed, ${WARN} warnings, ${FAIL} critical failures"
if [[ ${FAIL} -eq 0 ]]; then
    echo "    Core prerequisites ready!"
else
    echo "    Fix [FAIL] items before running ./scripts/setup.sh"
fi
exit ${FAIL}
