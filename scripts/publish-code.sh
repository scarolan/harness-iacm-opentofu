#!/usr/bin/env bash
# Optional helper when GIT_SOURCE=harness_code: creates `harness_iacm_opentofu` in Harness Code
# inside PROJECT_ID (creating the project first if needed) and pushes HEAD to main.
# Never modifies your local `origin` remote.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."

if [[ ! -f "${REPO_ROOT}/.env" ]]; then
    echo "ERROR: .env file not found. Copy .env.example to .env and fill in values."
    exit 1
fi
source "${REPO_ROOT}/.env"

BASE_URL="${HARNESS_BASE_URL:-https://app.harness.io}"
CODE_HOST="${HARNESS_CODE_HOST:-git.harness.io}"
PROJECT_NAME="${PROJECT_NAME:-IaCM OpenTofu Demo}"
REPO_NAME="harness_iacm_opentofu"

# Ensure dedicated project exists before creating a Harness Code repo in it
curl -sf -X POST "${BASE_URL}/ng/api/projects?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}" \
    -H "x-api-key: ${HARNESS_API_KEY}" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg id "${PROJECT_ID}" --arg name "${PROJECT_NAME}" --arg org "${ORG_ID}" '{
        project: {
            identifier: $id,
            name: $name,
            orgIdentifier: $org,
            description: "Dedicated project for Harness IaCM + OpenTofu migration demo",
            modules: ["IACM", "CD", "CI"]
        }
    }')" >/dev/null 2>&1 || true

ASKPASS=$(mktemp)
trap 'rm -f "${ASKPASS}"' EXIT
cat > "${ASKPASS}" <<'EOF'
#!/bin/sh
case "$1" in
    Username*) echo x-token-auth ;;
    *) echo "$HARNESS_API_KEY" ;;
esac
EOF
chmod 700 "${ASKPASS}"
export HARNESS_API_KEY GIT_ASKPASS="${ASKPASS}" GIT_TERMINAL_PROMPT=0

echo "==> Publishing $(git -C "${REPO_ROOT}" rev-parse --short HEAD) to ${CODE_HOST}/${HARNESS_ACCOUNT_ID}/${ORG_ID}/${PROJECT_ID}/${REPO_NAME}"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    "${BASE_URL}/gateway/code/api/v1/repos?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}" \
    -H "x-api-key: ${HARNESS_API_KEY}" \
    -H "Content-Type: application/json" \
    -d "{\"identifier\": \"${REPO_NAME}\", \"description\": \"Harness IaCM + OpenTofu (TFC Migration Demo)\", \"default_branch\": \"main\", \"is_public\": false, \"readme\": false}")
case "${code}" in
    2*) echo "       repo created" ;;
    409) echo "       repo already exists" ;;
    *) echo "ERROR: creating repo returned HTTP ${code}"; exit 1 ;;
esac

git -C "${REPO_ROOT}" -c credential.helper= push --force \
    "https://${CODE_HOST}/${HARNESS_ACCOUNT_ID}/${ORG_ID}/${PROJECT_ID}/${REPO_NAME}.git" HEAD:main

echo ""
echo "==> Published to Harness Code. Set GIT_SOURCE=harness_code in .env, then run ./scripts/setup.sh"
