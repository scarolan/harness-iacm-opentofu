#!/usr/bin/env bash
# Cleanly tears down the entire TFC -> Harness IaCM + OpenTofu demo:
#   1. Destroys Workspace 2 (`tofu_encrypted_state`) FIRST (while its S3 bucket & KMS key still exist)
#   2. Destroys Workspace 1 (`tofu_aws_app`) (deletes Lambda, DynamoDB, S3 buckets, KMS key)
#   3. Deletes trigger, workspaces, Variable Set, policies, connectors, secrets,
#      AWS Secrets Manager secrets, and the k8s `vault-private` Deployment/Service.
#   Pipelines are KEPT: execution logs are keyed by pipeline ID + run number, so deleting
#   and re-creating a pipeline makes new runs show old runs' step logs. setup.sh updates
#   them in place.
#   Pass `--delete-pipelines` to delete them anyway, or `--delete-project` to remove the
#   whole project (re-creating it with the same PROJECT_ID has the same log caveat).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."

if [[ ! -f "${REPO_ROOT}/.env" ]]; then
    echo "ERROR: .env file not found."
    exit 1
fi
source "${REPO_ROOT}/.env"

DELETE_PROJECT=""
DELETE_PIPELINES=""
for arg in "$@"; do
    case "${arg}" in
        --delete-project) DELETE_PROJECT="--delete-project"; DELETE_PIPELINES="yes" ;;
        --delete-pipelines) DELETE_PIPELINES="yes" ;;
        *) echo "Unknown argument: ${arg}"; exit 1 ;;
    esac
done
BASE_URL="${HARNESS_BASE_URL:-https://app.harness.io}"
K8S_NAMESPACE="${K8S_NAMESPACE:-harness-ci}"
NAME_PREFIX="${NAME_PREFIX:-tofu-demo}"
IACM_API="${BASE_URL}/iacm/api/orgs/${ORG_ID}/projects/${PROJECT_ID}"
NG_SCOPE="accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}"
DESTROY_TIMEOUT=600

harness_api() {
    local method="$1" url="$2"
    shift 2
    curl -sf -X "${method}" "${url}" \
        -H "x-api-key: ${HARNESS_API_KEY}" \
        -H "Harness-Account: ${HARNESS_ACCOUNT_ID}" \
        "$@"
}

run_destroy() {
    local ws="$1" tmp exec_id status elapsed=0
    if ! harness_api GET "${IACM_API}/workspaces/${ws}" >/dev/null 2>&1; then
        echo "       ${ws} does not exist, skipping destroy"
        return 0
    fi
    tmp=$(mktemp)
    cat > "${tmp}" <<EOF
pipeline:
  identifier: tofu_destroy
  stages:
    - stage:
        identifier: opentofu_destroy
        type: IACM
        spec:
          workspace: ${ws}
EOF
    exec_id=$(curl -sf -X POST \
        "${BASE_URL}/pipeline/api/pipeline/execute/tofu_destroy?${NG_SCOPE}&moduleType=IACM" \
        -H "x-api-key: ${HARNESS_API_KEY}" \
        -H "Content-Type: application/yaml" \
        --data-binary "@${tmp}" | jq -r '.data.planExecution.uuid' || true)
    rm -f "${tmp}"
    if [[ -z "${exec_id}" || "${exec_id}" == "null" ]]; then
        echo "ERROR: could not start tofu_destroy for ${ws}. Stopping before deleting state."
        exit 1
    fi
    echo "       Destroying ${ws} (execution ${exec_id})..."
    while [[ ${elapsed} -lt ${DESTROY_TIMEOUT} ]]; do
        status=$(curl -sf "${BASE_URL}/pipeline/api/pipelines/execution/v2/${exec_id}?${NG_SCOPE}" \
            -H "x-api-key: ${HARNESS_API_KEY}" | jq -r '.data.pipelineExecutionSummary.status' 2>/dev/null || echo "Unknown")
        case "${status}" in
            Running|Queued|NotStarted|AsyncWaiting|TaskWaiting|ResourceWaiting|Unknown|"") ;;
            *) break ;;
        esac
        sleep 10
        elapsed=$((elapsed + 10))
    done
    if [[ "${status}" != "Success" ]]; then
        echo "ERROR: tofu_destroy for ${ws} ended with '${status}'. Fix and re-run teardown before deleting workspaces."
        exit 1
    fi
    echo "       ${ws} destroyed cleanly."
}

echo "==> Harness IaCM + OpenTofu Demo Teardown (project: ${PROJECT_ID})"
echo ""

echo "[1/7] Destroying AWS resources via OpenTofu (consumer first, then foundation)..."
run_destroy "tofu_encrypted_state"
run_destroy "tofu_aws_app"

echo "[2/7] Deleting triggers..."
harness_api DELETE "${BASE_URL}/pipeline/api/triggers/weekday_tofu_drift?${NG_SCOPE}&targetIdentifier=tofu_drift" >/dev/null 2>&1 || true

if [[ -n "${DELETE_PIPELINES}" ]]; then
    echo "[3/7] Deleting pipelines..."
    for p in tofu_live_apply tofu_provision tofu_drift tofu_destroy; do
        harness_api DELETE "${BASE_URL}/pipeline/api/pipelines/${p}?${NG_SCOPE}" >/dev/null 2>&1 || true
    done
else
    echo "[3/7] Keeping pipelines (re-used by setup.sh; pass --delete-pipelines to remove)"
fi

echo "[4/7] Deleting OpenTofu workspaces & Variable Set..."
harness_api DELETE "${IACM_API}/workspaces/tofu_encrypted_state" >/dev/null 2>&1 || true
harness_api DELETE "${IACM_API}/workspaces/tofu_aws_app" >/dev/null 2>&1 || true
harness_api DELETE "${IACM_API}/variable-set/platform_shared_secrets" >/dev/null 2>&1 || true

echo "[5/7] Deleting project-scope policy sets & policies..."
for sid in tofu_plan_governance tofu_workspace_governance tofu_migration_governance; do
    harness_api DELETE "${BASE_URL}/pm/api/v1/policysets/${sid}?${NG_SCOPE}" >/dev/null 2>&1 || true
done
for pid in tofu_restrict_cost_sizing tofu_require_encryption tofu_require_tags tofu_workspace_opentofu_only; do
    harness_api DELETE "${BASE_URL}/pm/api/v1/policies/${pid}?${NG_SCOPE}" >/dev/null 2>&1 || true
done

echo "[6/7] Deleting AWS Secrets Manager secrets, Harness secrets & connectors..."
# Force-delete (no recovery window) every ASM secret this demo created, including
# timestamped names from setup.sh's fallback, so the names can be re-used right away.
# Runs before the Harness secrets are deleted, because a Harness delete only schedules them.
AWS_CLI_PROFILE="${AWS_PROFILE:-default}"
if aws sts get-caller-identity --profile "${AWS_CLI_PROFILE}" >/dev/null 2>&1; then
    for name in $(aws secretsmanager list-secrets --region "${AWS_REGION}" --profile "${AWS_CLI_PROFILE}" \
            --include-planned-deletion --filters "Key=name,Values=iacm-demo/${NAME_PREFIX}_" \
            --query 'SecretList[].Name' --output text); do
        aws secretsmanager delete-secret --region "${AWS_REGION}" --profile "${AWS_CLI_PROFILE}" \
            --secret-id "${name}" --force-delete-without-recovery >/dev/null 2>&1 \
            && echo "       force-deleted ASM secret ${name}"
    done
else
    echo "       WARN: AWS CLI not authenticated (profile ${AWS_CLI_PROFILE}); ASM secrets under iacm-demo/${NAME_PREFIX}_ are left for their recovery window"
fi
for sid in vault_observability_key asm_webhook_secret vault_private_root_token; do
    harness_api DELETE "${BASE_URL}/ng/api/v2/secrets/${sid}?${NG_SCOPE}" >/dev/null 2>&1 || true
done
for cid in vault_private_k8s aws_secrets_manager github_opentofu_repo "${AWS_CONNECTOR:-}"; do
    [[ -z "${cid}" || "${cid}" == org.* || "${cid}" == account.* ]] && continue
    harness_api DELETE "${BASE_URL}/ng/api/connectors/${cid}?${NG_SCOPE}" >/dev/null 2>&1 || true
done

echo "[7/7] Cleaning up k8s Private Vault..."
kubectl -n "${K8S_NAMESPACE}" delete -f "${REPO_ROOT}/vault/k8s-private-vault.yaml" --ignore-not-found >/dev/null 2>&1 || true
kubectl -n "${K8S_NAMESPACE}" delete secret vault-private-bootstrap --ignore-not-found >/dev/null 2>&1 || true

if [[ "${DELETE_PROJECT}" == "--delete-project" ]]; then
    echo "    Deleting dedicated project '${PROJECT_ID}'..."
    harness_api DELETE "${BASE_URL}/ng/api/projects/${PROJECT_ID}?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}" >/dev/null 2>&1 || true
fi

echo ""
echo "==> Teardown complete!"
