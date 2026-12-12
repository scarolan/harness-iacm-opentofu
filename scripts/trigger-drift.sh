#!/usr/bin/env bash
# Modifies the `Environment` tag on the serverless event ingestor Lambda out-of-band via AWS CLI
# so the next OpenTofu drift scan (`tofu_drift`) flags `tofu_aws_app` as Drifted with a field diff.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."

if [[ ! -f "${REPO_ROOT}/.env" ]]; then
    echo "ERROR: .env file not found."
    exit 1
fi
source "${REPO_ROOT}/.env"

NAME_PREFIX="${NAME_PREFIX:-tofu-demo}"
ENVIRONMENT="${ENVIRONMENT:-dev}"
FUNC_NAME="${NAME_PREFIX}-${ENVIRONMENT}-ingestor"

echo "==> Triggering out-of-band drift on Lambda '${FUNC_NAME}' in ${AWS_REGION}..."

FUNC_ARN=$(aws lambda get-function \
    --region "${AWS_REGION}" \
    --profile "${AWS_PROFILE:-default}" \
    --function-name "${FUNC_NAME}" \
    --query 'Configuration.FunctionArn' \
    --output text 2>/dev/null || true)

if [[ -z "${FUNC_ARN}" || "${FUNC_ARN}" == "None" ]]; then
    echo "ERROR: Lambda function '${FUNC_NAME}' not found in ${AWS_REGION}."
    echo "       Run the provision pipeline on 'tofu_aws_app' first."
    exit 1
fi

echo "    Function ARN: ${FUNC_ARN}"
echo "    Changing tag 'Environment' -> 'console-hotfix-drift'..."

aws lambda tag-resource \
    --region "${AWS_REGION}" \
    --profile "${AWS_PROFILE:-default}" \
    --resource "${FUNC_ARN}" \
    --tags Environment=console-hotfix-drift

echo ""
echo "==> Drift injected! Run 'OpenTofu - Detect Drift' on 'tofu_aws_app' to capture the diff."
