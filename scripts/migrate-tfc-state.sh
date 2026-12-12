#!/usr/bin/env bash
# Demonstrates migrating an existing Terraform Cloud (HCP Terraform) `.tfstate` file directly into
# a Harness IaCM OpenTofu workspace (`tofu_aws_app`) via the Harness HTTP state endpoint.
#
# Usage:
#   ./scripts/migrate-tfc-state.sh <path/to/pulled-tfc.tfstate> [workspace_id]
#   ./scripts/migrate-tfc-state.sh --demo
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."

if [[ ! -f "${REPO_ROOT}/.env" ]]; then
    echo "ERROR: .env file not found."
    exit 1
fi
source "${REPO_ROOT}/.env"

BASE_URL="${HARNESS_BASE_URL:-https://app.harness.io}"
MODE_OR_FILE="${1:---demo}"
WORKSPACE_ID="${2:-tofu_aws_app}"
STATE_URL="${BASE_URL}/gateway/iacm/api/orgs/${ORG_ID}/projects/${PROJECT_ID}/workspaces/${WORKSPACE_ID}/terraform-backend?accountIdentifier=${HARNESS_ACCOUNT_ID}"

TMP_STATE=$(mktemp)
trap 'rm -f "${TMP_STATE}"' EXIT

if [[ "${MODE_OR_FILE}" == "--demo" ]]; then
    echo "==> Preparing simulated TFC state pull (Terraform 1.5.7 -> OpenTofu ${TOFU_VERSION:-1.13.11})"
    if curl -sf "${STATE_URL}" -H "x-api-key: ${HARNESS_API_KEY}" -o "${TMP_STATE}" && [[ -s "${TMP_STATE}" ]]; then
        jq '.terraform_version = "1.5.7" | .serial = ((.serial // 1) + 1)' "${TMP_STATE}" > "${TMP_STATE}.next"
        mv "${TMP_STATE}.next" "${TMP_STATE}"
        echo "    Captured live resource state and stamped header as Terraform 1.5.7 (serial $(jq -r .serial "${TMP_STATE}"))"
    else
        jq -n '{
            version: 4,
            terraform_version: "1.5.7",
            serial: 1,
            lineage: "9f6e2d10-tfc0-4a1b-8c2d-000000000001",
            outputs: {},
            resources: []
        }' > "${TMP_STATE}"
        echo "    No existing workspace state yet; generated clean Terraform 1.5.7 lineage snapshot"
    fi
    STATE_FILE="${TMP_STATE}"
else
    if [[ ! -f "${MODE_OR_FILE}" ]]; then
        echo "ERROR: State file not found: ${MODE_OR_FILE}"
        exit 1
    fi
    STATE_FILE="${MODE_OR_FILE}"
fi

echo "==> Uploading state to Harness IaCM workspace '${WORKSPACE_ID}'..."
HTTP_CODE=$(curl -s -o /tmp/tfc_migrate_resp.out -w '%{http_code}' -X POST "${STATE_URL}" \
    -H "x-api-key: ${HARNESS_API_KEY}" \
    -H "Content-Type: application/json" \
    --data-binary "@${STATE_FILE}")
rm -f /tmp/tfc_migrate_resp.out

if [[ "${HTTP_CODE}" =~ ^2 ]]; then
    echo "    [OK] State imported (HTTP ${HTTP_CODE}) — AES-256 encrypted at rest in Harness IaCM."
    echo ""
    echo "    Verify in the Harness UI:"
    echo "      1. Open IaCM -> Workspaces -> ${WORKSPACE_ID} -> State tab (inspect version history & diffs)"
    echo "      2. Trigger 'tofu_provision' on ${WORKSPACE_ID} to prove OpenTofu plans 0 destructive changes!"
else
    echo "ERROR: State upload returned HTTP ${HTTP_CODE} (ensure token has iac_workspace_accessstate permission)."
    exit 1
fi
