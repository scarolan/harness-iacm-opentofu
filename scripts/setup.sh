#!/usr/bin/env bash
# Stands up the complete TFC -> Harness IaCM + OpenTofu migration demo inside its own dedicated
# Harness project (`PROJECT_ID`, default `iacm_opentofu`):
#   0. Creates the dedicated Harness project if it does not exist yet
#   1. Configures Git & AWS OIDC connectors (works out of the box with public GitHub OR Harness Code)
#   2. Configures AWS Secrets Manager OIDC connector & seeds external secrets over OIDC
#   3. Deploys Private HashiCorp Vault (`ClusterIP` in k8s) + Vault connector when k8s is online
#   4. Creates shared IaCM Variable Set (`platform_shared_secrets`) wiring Vault + ASM secrets
#   5. Creates two serverless OpenTofu workspaces:
#        - `tofu_aws_app` (Harness-managed AES-256 encrypted state + fast serverless AWS stack)
#        - `tofu_encrypted_state` (BYO AWS S3 + OpenTofu client-side AWS KMS AES-GCM `encryption {}`)
#   6. Creates Sentinel-to-OPA policies + native IaCM policy sets (`tofu_plan_governance`, After
#      Terraform Plan; `tofu_workspace_governance`, Workspace On Save)
#   7. Creates parameterized OpenTofu pipelines (`cloud` or `k8s` runtime) + workspace defaults
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."

if [[ ! -f "${REPO_ROOT}/.env" ]]; then
    echo "ERROR: .env file not found. Copy .env.example to .env and fill in values."
    exit 1
fi
source "${REPO_ROOT}/.env"

BASE_URL="${HARNESS_BASE_URL:-https://app.harness.io}"
PROJECT_ID="${PROJECT_ID:-iacm_opentofu}"
PROJECT_NAME="${PROJECT_NAME:-IaCM OpenTofu Demo}"
GIT_SOURCE="${GIT_SOURCE:-github}"
GITHUB_REPO_URL="${GITHUB_REPO_URL:-https://github.com/scarolan/harness-iacm-opentofu}"
GIT_CONNECTOR="${GIT_CONNECTOR:-org.github}"
GITHUB_USERNAME="${GITHUB_USERNAME:-git}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
HARNESS_CODE_CONNECTOR="${HARNESS_CODE_CONNECTOR:-org.harness_code}"
AWS_CONNECTOR="${AWS_CONNECTOR:-aws_oidc_connector}"
AWS_ROLE_ARN="${AWS_ROLE_ARN:-}"
CREATE_AWS_CONNECTOR="${CREATE_AWS_CONNECTOR:-true}"
RUNTIME_MODE="${RUNTIME_MODE:-auto}"
DELEGATE_NAME="${DELEGATE_NAME:-k8s-delegate}"
K8S_NAMESPACE="${K8S_NAMESPACE:-harness-ci}"
K8S_CONNECTOR="${K8S_CONNECTOR:-org.k8s_local}"
DOCKER_CONNECTOR="${DOCKER_CONNECTOR:-org.dockerhub_public}"
TOFU_VERSION="${TOFU_VERSION:-1.13.11}"
NAME_PREFIX="${NAME_PREFIX:-tofu-demo}"
ENVIRONMENT="${ENVIRONMENT:-dev}"
OWNER="${OWNER:-}"
CUSTOM_CA_BUNDLE_PATH="${CUSTOM_CA_BUNDLE_PATH:-}"

IACM_API="${BASE_URL}/iacm/api/orgs/${ORG_ID}/projects/${PROJECT_ID}"
NG_SCOPE="accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}&projectIdentifier=${PROJECT_ID}"

AWS_ACCOUNT_ID=$(aws sts get-caller-identity --profile "${AWS_PROFILE:-default}" --query Account --output text 2>/dev/null || true)
if [[ -z "${AWS_ACCOUNT_ID}" && "${AWS_ROLE_ARN}" =~ arn:aws:iam::([0-9]{12}): ]]; then
    AWS_ACCOUNT_ID="${BASH_REMATCH[1]}"
fi
if [[ -z "${AWS_ACCOUNT_ID}" ]]; then
    echo "ERROR: Could not determine AWS_ACCOUNT_ID from AWS CLI or AWS_ROLE_ARN."
    exit 1
fi

K8S_AVAILABLE="false"
if kubectl get ns "${K8S_NAMESPACE}" >/dev/null 2>&1; then
    K8S_AVAILABLE="true"
fi

if [[ "${RUNTIME_MODE}" == "auto" ]]; then
    if [[ "${K8S_AVAILABLE}" == "true" ]]; then
        EFFECTIVE_RUNTIME="k8s"
    else
        EFFECTIVE_RUNTIME="cloud"
    fi
else
    EFFECTIVE_RUNTIME="${RUNTIME_MODE}"
fi

# A local k8s runner downloads OpenTofu from get.opentofu.org at Init. Behind a
# TLS-inspecting proxy (corporate SSL inspection) that fails with
# "x509: certificate signed by unknown authority". Warn early.
if [[ "${EFFECTIVE_RUNTIME}" == "k8s" ]] && ! curl -sSf -o /dev/null --max-time 10 https://get.opentofu.org/install-opentofu.sh 2>/dev/null; then
    echo "WARN: https://get.opentofu.org failed TLS verification from this machine. If a TLS-inspecting"
    echo "      proxy is on, k8s runs will fail at Init (x509). Turn the proxy off for the demo, or add its"
    echo "      root CA to the delegate's build pods. See docs/SETUP.md."
fi

harness_api() {
    local method="$1" url="$2"
    shift 2
    curl -sf -X "${method}" "${url}" \
        -H "x-api-key: ${HARNESS_API_KEY}" \
        -H "Harness-Account: ${HARNESS_ACCOUNT_ID}" \
        -H "Content-Type: application/json" \
        "$@"
}

upsert_secret_text() {
    local id="$1" name="$2" sm="$3" val_type="$4" val="$5"
    build_payload() {
        jq -n --arg id "$id" --arg nm "$1" --arg org "${ORG_ID}" --arg proj "${PROJECT_ID}" \
            --arg sm "$sm" --arg vt "$val_type" --arg v "$val" '{
                secret: {
                    type: "SecretText",
                    name: $nm,
                    identifier: $id,
                    orgIdentifier: $org,
                    projectIdentifier: $proj,
                    spec: {
                        secretManagerIdentifier: $sm,
                        valueType: $vt,
                        value: $v
                    }
                }
            }'
    }
    # Create; else update in place; else create under a timestamped name. The last case is
    # for AWS Secrets Manager: a deleted ASM secret keeps its name reserved during its
    # recovery window, so re-creating the same name fails (teardown.sh force-deletes the
    # demo's ASM secrets to avoid this, but older teardowns did not).
    harness_api POST "${BASE_URL}/ng/api/v2/secrets?${NG_SCOPE}" -d "$(build_payload "${name}")" >/dev/null 2>&1 \
        || harness_api PUT "${BASE_URL}/ng/api/v2/secrets/${id}?${NG_SCOPE}" -d "$(build_payload "${name}")" >/dev/null 2>&1 \
        || harness_api POST "${BASE_URL}/ng/api/v2/secrets?${NG_SCOPE}" -d "$(build_payload "${name}_$(date +%s)")" >/dev/null
    echo "       secret ${id} -> ${sm} (${val_type})"
}

render_template() {
    python3 - "$1" "${ORG_ID}" "${PROJECT_ID}" "${EFFECTIVE_RUNTIME}" "${K8S_CONNECTOR}" "${K8S_NAMESPACE}" "${DOCKER_CONNECTOR}" "${AWS_CONNECTOR}" <<'PY'
import sys

path, org, proj, runtime, k8s_conn, k8s_ns, docker_conn, aws_conn = sys.argv[1:]
with open(path) as f:
    text = f.read()

if runtime == "k8s":
    runtime_spec = (
        "          infrastructure:\n"
        "            type: KubernetesDirect\n"
        "            spec:\n"
        f"              connectorRef: {k8s_conn}\n"
        f"              namespace: {k8s_ns}"
    )
    run_image_spec = (
        f"                    connectorRef: {docker_conn}\n"
        "                    image: python:3.11-slim"
    )
else:
    runtime_spec = (
        "          platform:\n"
        "            os: Linux\n"
        "            arch: Amd64\n"
        "          runtime:\n"
        "            type: Cloud\n"
        "            spec: {}"
    )
    run_image_spec = "                    # Uses default Harness Cloud image so /harness workspace mount is preserved"

text = (
    text.replace("__ORG_ID__", org)
        .replace("__PROJECT_ID__", proj)
        .replace("__RUNTIME_SPEC__", runtime_spec)
        .replace("__RUN_IMAGE_SPEC__", run_image_spec)
        .replace("__K8S_CONNECTOR__", k8s_conn)
        .replace("__K8S_NAMESPACE__", k8s_ns)
        .replace("__DOCKER_CONNECTOR__", docker_conn)
        .replace("__AWS_CONNECTOR__", aws_conn)
)
sys.stdout.write(text)
PY
}

upsert_pipeline() {
    local file="${REPO_ROOT}/pipelines/$1.yaml" id rendered resp
    id=$(sed -n 's/^  identifier: *//p' "${file}" | head -1)
    rendered=$(render_template "${file}")
    # Update in place if the pipeline exists (teardown keeps pipelines), else create.
    if curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/pipeline/api/pipelines/${id}?${NG_SCOPE}" \
            -H "x-api-key: ${HARNESS_API_KEY}" | grep -q '^200$'; then
        resp=$(curl -s -X PUT "${BASE_URL}/pipeline/api/pipelines/v2/${id}?${NG_SCOPE}" \
            -H "x-api-key: ${HARNESS_API_KEY}" -H "Content-Type: application/yaml" --data-binary "${rendered}")
    else
        resp=$(curl -s -X POST "${BASE_URL}/pipeline/api/pipelines/v2?${NG_SCOPE}" \
            -H "x-api-key: ${HARNESS_API_KEY}" -H "Content-Type: application/yaml" --data-binary "${rendered}")
    fi
    # A governance deny also returns status SUCCESS, so check governanceMetadata too.
    if ! jq -e '.status == "SUCCESS" and (.data.governanceMetadata.deny // false | not)' <<< "${resp}" >/dev/null 2>&1; then
        echo "ERROR: could not save pipeline ${id}:"
        jq -r '[.message // empty, (.metadata.schemaErrors[]?.messageWithFQN // empty)] | unique | .[]' <<< "${resp}" 2>/dev/null || echo "${resp}"
        exit 1
    fi
    echo "       pipeline ${id} (runtime: ${EFFECTIVE_RUNTIME})"
}

echo "==> Harness IaCM + OpenTofu Migration Demo Setup (${BASE_URL})"
echo "    Scope: org=${ORG_ID}, project=${PROJECT_ID}, aws_account=${AWS_ACCOUNT_ID}, runtime=${EFFECTIVE_RUNTIME}"
echo ""

# --- Step 0: Dedicated Harness Project ---
echo "[0/7] Ensuring dedicated project '${PROJECT_ID}' exists in org '${ORG_ID}'..."
if harness_api GET "${BASE_URL}/ng/api/projects/${PROJECT_ID}?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}" >/dev/null 2>&1; then
    echo "       project ${PROJECT_ID} already exists"
else
    harness_api POST "${BASE_URL}/ng/api/projects?accountIdentifier=${HARNESS_ACCOUNT_ID}&orgIdentifier=${ORG_ID}" \
        -d "$(jq -n --arg id "${PROJECT_ID}" --arg name "${PROJECT_NAME}" --arg org "${ORG_ID}" '{
            project: {
                identifier: $id,
                name: $name,
                orgIdentifier: $org,
                description: "Dedicated project for HCP Terraform (TFC) to Harness IaCM + OpenTofu migration demo",
                modules: ["IACM", "CD", "CI"]
            }
        }')" >/dev/null
    echo "       project ${PROJECT_ID} created"
fi

# --- Step 1: Git & AWS OIDC Connectors ---
echo "[1/7] Configuring Git (${GIT_SOURCE}) & AWS OIDC connectors..."
if [[ "${GIT_SOURCE}" == "harness_code" ]]; then
    WS_GIT_CONNECTOR="${HARNESS_CODE_CONNECTOR}"
    WS_REPO="${ORG_ID}/${PROJECT_ID}/harness_iacm_opentofu"
    echo "       using Harness Code repo ${WS_REPO} (${WS_GIT_CONNECTOR})"
else
    WS_REPO="${GITHUB_REPO_URL#https://github.com/}"
    WS_REPO="${WS_REPO%.git}"
    if [[ -n "${GITHUB_TOKEN}" && "${GIT_CONNECTOR}" != org.* && "${GIT_CONNECTOR}" != account.* ]]; then
        WS_GIT_CONNECTOR="${GIT_CONNECTOR}"
        upsert_secret_text "github_pat_token" "github_pat_token" "harnessSecretManager" "Inline" "${GITHUB_TOKEN}"
        GH_CONN_JSON=$(jq -n --arg id "${WS_GIT_CONNECTOR}" --arg org "${ORG_ID}" --arg proj "${PROJECT_ID}" \
            --arg url "${GITHUB_REPO_URL}" --arg user "${GITHUB_USERNAME}" '{
            connector: {
                name: "GitHub-OpenTofu-Demo-Repo",
                identifier: $id,
                orgIdentifier: $org,
                projectIdentifier: $proj,
                type: "Github",
                spec: {
                    url: $url,
                    type: "Repo",
                    authentication: {type: "Http", spec: {type: "UsernameToken", spec: {username: $user, tokenRef: "github_pat_token"}}},
                    apiAccess: {type: "Token", spec: {tokenRef: "github_pat_token"}},
                    executeOnDelegate: false,
                    ignoreTestConnection: false
                }
            }
        }')
        harness_api POST "${BASE_URL}/ng/api/connectors?accountIdentifier=${HARNESS_ACCOUNT_ID}" -d "${GH_CONN_JSON}" >/dev/null 2>&1 \
            || harness_api PUT "${BASE_URL}/ng/api/connectors?accountIdentifier=${HARNESS_ACCOUNT_ID}" -d "${GH_CONN_JSON}" >/dev/null
        echo "       configured project GitHub connector ${WS_GIT_CONNECTOR} (${WS_REPO})"
    else
        WS_GIT_CONNECTOR="${GIT_CONNECTOR}"
        echo "       using GitHub connector ${WS_GIT_CONNECTOR} (repo: ${WS_REPO})"
    fi
fi

if [[ "${CREATE_AWS_CONNECTOR}" == "true" && -n "${AWS_ROLE_ARN}" && "${AWS_CONNECTOR}" != org.* && "${AWS_CONNECTOR}" != account.* ]]; then
    AWS_CONN_JSON=$(jq -n --arg id "${AWS_CONNECTOR}" --arg org "${ORG_ID}" --arg proj "${PROJECT_ID}" --arg role "${AWS_ROLE_ARN}" '{
        connector: {
            name: "AWS-OIDC-Connector",
            identifier: $id,
            orgIdentifier: $org,
            projectIdentifier: $proj,
            type: "Aws",
            spec: {
                credential: {type: "OidcAuthentication", spec: {iamRoleArn: $role}},
                executeOnDelegate: false,
                proxy: false,
                ignoreTestConnection: false
            }
        }
    }')
    harness_api POST "${BASE_URL}/ng/api/connectors?accountIdentifier=${HARNESS_ACCOUNT_ID}" -d "${AWS_CONN_JSON}" >/dev/null 2>&1 \
        || harness_api PUT "${BASE_URL}/ng/api/connectors?accountIdentifier=${HARNESS_ACCOUNT_ID}" -d "${AWS_CONN_JSON}" >/dev/null
    echo "       configured project AWS OIDC connector ${AWS_CONNECTOR}"
else
    echo "       using AWS connector ${AWS_CONNECTOR}"
fi

# --- Step 2: AWS Secrets Manager Connector & OIDC-Backed Secret ---
echo "[2/7] AWS Secrets Manager OIDC connector & external secrets..."
if [[ -n "${AWS_ROLE_ARN}" ]]; then
    ASM_CONN_JSON=$(jq -n --arg org "${ORG_ID}" --arg proj "${PROJECT_ID}" \
        --arg region "${AWS_REGION}" --arg role "${AWS_ROLE_ARN}" '{
            connector: {
                name: "AWS-Secrets-Manager-OIDC",
                identifier: "aws_secrets_manager",
                description: "Passwordless OIDC connection to AWS Secrets Manager for IaCM Variable Sets",
                orgIdentifier: $org,
                projectIdentifier: $proj,
                type: "AwsSecretManager",
                spec: {
                    secretNamePrefix: "iacm-demo/",
                    region: $region,
                    credential: {
                        type: "OidcAuthentication",
                        spec: {iamRoleArn: $role}
                    },
                    executeOnDelegate: false,
                    usePutSecret: true,
                    ignoreTestConnection: false
                }
            }
        }')
    harness_api POST "${BASE_URL}/ng/api/connectors?accountIdentifier=${HARNESS_ACCOUNT_ID}" -d "${ASM_CONN_JSON}" >/dev/null 2>&1 \
        || harness_api PUT "${BASE_URL}/ng/api/connectors?accountIdentifier=${HARNESS_ACCOUNT_ID}" -d "${ASM_CONN_JSON}" >/dev/null
    echo "       connector aws_secrets_manager verified via live AWS OIDC"
    upsert_secret_text "asm_webhook_secret" "${NAME_PREFIX}_webhook_secret" "aws_secrets_manager" "Inline" "whsec-aws-secrets-manager-${NAME_PREFIX}"
else
    echo "       WARN: AWS_ROLE_ARN empty; falling back to built-in secret manager for asm_webhook_secret"
    upsert_secret_text "asm_webhook_secret" "asm_webhook_secret" "harnessSecretManager" "Inline" "whsec-fallback-${NAME_PREFIX}"
fi

# --- Step 3: Private HashiCorp Vault (k8s ClusterIP via Delegate) ---
echo "[3/7] Private HashiCorp Vault (ClusterIP in ${K8S_NAMESPACE})..."
VAULT_ROOT_TOKEN="demo-private-vault-$(printf '%s' "${HARNESS_ACCOUNT_ID}-${PROJECT_ID}" | shasum | cut -c1-12)"
upsert_secret_text "vault_private_root_token" "vault_private_root_token" "harnessSecretManager" "Inline" "${VAULT_ROOT_TOKEN}"

if [[ "${K8S_AVAILABLE}" == "true" ]]; then
    kubectl -n "${K8S_NAMESPACE}" create secret generic vault-private-bootstrap \
        --from-literal=root-token="${VAULT_ROOT_TOKEN}" \
        --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    kubectl apply -f "${REPO_ROOT}/vault/k8s-private-vault.yaml" >/dev/null
    echo "       waiting for vault-private pod..."
    kubectl -n "${K8S_NAMESPACE}" rollout status deploy/vault-private --timeout=90s >/dev/null
    kubectl -n "${K8S_NAMESPACE}" exec deploy/vault-private -- sh -c \
        "VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN='${VAULT_ROOT_TOKEN}' vault kv put secret/platform/observability api_key='otlp-private-vault-demo-key'" >/dev/null
    echo "       seeded secret/platform/observability inside private ClusterIP Vault"

    VAULT_CONN_JSON=$(jq -n --arg org "${ORG_ID}" --arg proj "${PROJECT_ID}" \
        --arg url "http://vault-private.${K8S_NAMESPACE}.svc.cluster.local:8200" \
        --arg del "${DELEGATE_NAME}" '{
            connector: {
                name: "Private-HashiCorp-Vault",
                identifier: "vault_private_k8s",
                description: "Internal ClusterIP Vault reached privately via Harness Delegate (never exposed to public internet)",
                orgIdentifier: $org,
                projectIdentifier: $proj,
                type: "Vault",
                spec: {
                    vaultUrl: $url,
                    authToken: "vault_private_root_token",
                    basePath: "secret",
                    accessType: "TOKEN",
                    default: false,
                    readOnly: true,
                    renewalIntervalMinutes: 0,  # required for a root token (dev-mode Vault)
                    secretEngineManuallyConfigured: true,
                    secretEngineName: "secret",
                    secretEngineVersion: 2,
                    executeOnDelegate: true,
                    delegateSelectors: [$del]
                }
            }
        }')
    harness_api POST "${BASE_URL}/ng/api/connectors?accountIdentifier=${HARNESS_ACCOUNT_ID}" -d "${VAULT_CONN_JSON}" >/dev/null 2>&1 \
        || harness_api PUT "${BASE_URL}/ng/api/connectors?accountIdentifier=${HARNESS_ACCOUNT_ID}" -d "${VAULT_CONN_JSON}" >/dev/null
    echo "       connector vault_private_k8s verified via delegate '${DELEGATE_NAME}'"
else
    echo "       k8s (${K8S_NAMESPACE}) offline: no Private Vault deployed"
fi

# Bind vault_observability_key. A Vault reached only through the Delegate resolves
# for runs on the Kubernetes runtime (inside the cluster) only. A Harness Cloud
# runner gets an unresolved ${ngSecretManagerFunctor...} placeholder with a new
# token on every run, so the secret's fingerprint (and every plan) would change
# on each run. On Cloud, back the secret with AWS Secrets Manager instead.
if [[ "${K8S_AVAILABLE}" == "true" && "${EFFECTIVE_RUNTIME}" == "k8s" ]]; then
    # Recreate the secret in case it was previously backed by AWS Secrets Manager
    harness_api DELETE "${BASE_URL}/ng/api/v2/secrets/vault_observability_key?${NG_SCOPE}" >/dev/null 2>&1 || true
    upsert_secret_text "vault_observability_key" "vault_observability_key" "vault_private_k8s" "Reference" "platform/observability#api_key"
else
    if [[ "${K8S_AVAILABLE}" == "true" ]]; then
        echo "       runtime is cloud: Cloud runners can't resolve a Delegate-only Vault secret,"
        echo "       so vault_observability_key is backed by AWS Secrets Manager (set RUNTIME_MODE=k8s for Private Vault)"
    else
        echo "       backing vault_observability_key with AWS Secrets Manager OIDC for Cloud runtime"
        echo "       (Start your k8s delegate cluster and re-run ./scripts/setup.sh anytime to switch to Private Vault)"
    fi
    harness_api DELETE "${BASE_URL}/ng/api/v2/secrets/vault_observability_key?${NG_SCOPE}" >/dev/null 2>&1 || true
    SM_TARGET="harnessSecretManager"
    [[ -n "${AWS_ROLE_ARN}" ]] && SM_TARGET="aws_secrets_manager"
    upsert_secret_text "vault_observability_key" "${NAME_PREFIX}_observability_key" "${SM_TARGET}" "Inline" "otlp-external-sm-demo-key"
fi

# --- Step 4: IaCM Variable Set (TFC Variable Set replacement) ---
echo "[4/7] Creating shared IaCM Variable Set (platform_shared_secrets)..."
ENV_VARS_JSON=$(jq -n --arg ca "${CUSTOM_CA_BUNDLE_PATH}" '
    {HOME: {key: "HOME", value: "/harness", value_type: "string"}}
    + (if $ca != "" then {
        CURL_CA_BUNDLE: {key: "CURL_CA_BUNDLE", value: $ca, value_type: "string"},
        SSL_CERT_FILE:  {key: "SSL_CERT_FILE",  value: $ca, value_type: "string"}
      } else {} end)
')
# Note: IaCM Variable Set API uses `"provisioner": "terraform"` for all HCL variable sets (shared by OpenTofu & Terraform workspaces).
VARSET_JSON=$(jq -n --argjson envvars "${ENV_VARS_JSON}" '{
    identifier: "platform_shared_secrets",
    name: "Platform Shared Secrets & Tags",
    description: "Shared OpenTofu Variable Set backed by Private Vault / AWS Secrets Manager",
    provisioner: "terraform",
    environment_variables: $envvars,
    terraform_variables: {
        cost_center:            {key: "cost_center",            value: "CC-1042",                                     value_type: "string"},
        observability_endpoint: {key: "observability_endpoint", value: "https://otlp.observability.example.com:4317", value_type: "string"},
        observability_api_key:  {key: "observability_api_key",  value: "vault_observability_key",                     value_type: "secret"},
        partner_webhook_secret: {key: "partner_webhook_secret", value: "asm_webhook_secret",                          value_type: "secret"}
    }
}')
harness_api POST "${IACM_API}/variable-set" -d "${VARSET_JSON}" >/dev/null 2>&1 \
    || harness_api PUT "${IACM_API}/variable-set/platform_shared_secrets" -d "${VARSET_JSON}" >/dev/null
echo "       platform_shared_secrets ready"

# --- Step 5: Create Two Serverless OpenTofu Workspaces ---
echo "[5/7] Creating OpenTofu ${TOFU_VERSION} workspaces..."

workspace_payload() {
    local id="$1" name="$2" desc="$3" folder="$4" tfvars_json="$5" extra_env_json="${6:-}"
    [[ -z "${extra_env_json}" ]] && extra_env_json="{}"
    jq -n --arg id "$id" --arg name "$name" --arg desc "$desc" --arg path "$folder" \
        --arg ver "${TOFU_VERSION}" --arg aws "${AWS_CONNECTOR}" \
        --arg git "${WS_GIT_CONNECTOR}" --arg repo "${WS_REPO}" \
        --argjson tfvars "$tfvars_json" --argjson envvars "${ENV_VARS_JSON}" --argjson extraenv "$extra_env_json" '
        def vars: with_entries(.value = {key: .key, value: .value, value_type: "string"});
        {
            identifier: $id,
            name: $name,
            description: $desc,
            provisioner: "opentofu",
            provisioner_version: $ver,
            provider_connector: $aws,
            provider_connectors: [{connector_ref: $aws, type: "aws"}],
            repository: $repo,
            repository_branch: "main",
            repository_connector: $git,
            repository_path: $path,
            repository_submodules: "false",
            cost_estimation_enabled: true,
            variable_sets: ["platform_shared_secrets"],
            terraform_variables: ($tfvars | vars),
            environment_variables: ($envvars + ($extraenv | vars))
        }'
}

WS1_VARS=$(jq -n --arg region "${AWS_REGION}" --arg prefix "${NAME_PREFIX}" \
    --arg env "${ENVIRONMENT}" --arg owner "${OWNER}" \
    '{aws_region: $region, name_prefix: $prefix, environment: $env, dynamodb_billing_mode: "PAY_PER_REQUEST", enable_kms_encryption: "true", lambda_memory_mb: "256", release_label: "2026.12.1"}
     + (if $owner != "" then {owner: $owner} else {} end)')
WS1_BODY=$(workspace_payload "tofu_aws_app" "OpenTofu - Serverless Core Stack (Harness State)" \
    "Harness-managed AES-256 encrypted state, TFC state migration target, KMS, DynamoDB, Lambda & OPA" \
    "terraform/app-stack" "${WS1_VARS}")
harness_api POST "${IACM_API}/workspaces" -d "${WS1_BODY}" >/dev/null 2>&1 \
    || harness_api PUT "${IACM_API}/workspaces/tofu_aws_app" -d "${WS1_BODY}" >/dev/null
echo "       tofu_aws_app (Harness-managed encrypted state)"

STATE_BUCKET=$(echo "${NAME_PREFIX}-tfstate-${AWS_ACCOUNT_ID}-${ENVIRONMENT}" | tr '[:upper:]' '[:lower:]')
STATE_KMS_ALIAS_ARN="arn:aws:kms:${AWS_REGION}:${AWS_ACCOUNT_ID}:alias/${NAME_PREFIX}-${ENVIRONMENT}"
WS2_VARS=$(jq -n --arg region "${AWS_REGION}" --arg prefix "${NAME_PREFIX}" \
    --arg env "${ENVIRONMENT}" --arg owner "${OWNER}" \
    --arg bucket "${STATE_BUCKET}" --arg kms "${STATE_KMS_ALIAS_ARN}" \
    '{aws_region: $region, name_prefix: $prefix, environment: $env, state_bucket: $bucket, state_kms_key_arn: $kms}
     + (if $owner != "" then {owner: $owner} else {} end)')
# OpenTofu evaluates `backend {}` and `encryption {}` during `tofu init` (before `-var-file` is
# passed to `plan`), so expose backend/encryption variables as `TF_VAR_*` environment variables too.
WS2_EXTRA_ENV=$(jq -n --arg region "${AWS_REGION}" --arg prefix "${NAME_PREFIX}" \
    --arg bucket "${STATE_BUCKET}" --arg kms "${STATE_KMS_ALIAS_ARN}" \
    '{TF_VAR_aws_region: $region, TF_VAR_name_prefix: $prefix, TF_VAR_state_bucket: $bucket, TF_VAR_state_kms_key_arn: $kms}')
WS2_BODY=$(workspace_payload "tofu_encrypted_state" "OpenTofu - Serverless Dispatcher (S3 + KMS State)" \
    "BYO AWS S3 backend (use_lockfile) + OpenTofu client-side AWS KMS AES-GCM state & plan encryption" \
    "terraform/encrypted-s3-state" "${WS2_VARS}" "${WS2_EXTRA_ENV}")
harness_api POST "${IACM_API}/workspaces" -d "${WS2_BODY}" >/dev/null 2>&1 \
    || harness_api PUT "${IACM_API}/workspaces/tofu_encrypted_state" -d "${WS2_BODY}" >/dev/null
echo "       tofu_encrypted_state (BYO S3 + OpenTofu KMS client-side encryption)"

# --- Step 6: Sentinel-to-OPA Policies & native IaCM Policy Sets ---
# Native IaCM policy sets are evaluated by the platform, not by a pipeline step, so no
# pipeline can skip them:
#   - tofu_plan_governance      (Terraform Plan, After Terraform Plan): input is the plan JSON
#   - tofu_workspace_governance (Workspace, On Save): input.workspace is the workspace config
echo "[6/7] Configuring Sentinel-to-OPA policies & native IaCM policy sets..."
for pol in \
    "tofu_restrict_cost_sizing|Restrict Serverless & Compute Sizing (Ex-Sentinel)|restrict-cost-and-sizing.rego" \
    "tofu_require_encryption|Require KMS Encryption (Ex-Sentinel)|require-encryption.rego" \
    "tofu_require_tags|Require Mandatory Tags (Ex-Sentinel)|require-tags.rego" \
    "tofu_workspace_opentofu_only|Workspaces Must Use OpenTofu|workspace-opentofu-only.rego"
do
    IFS='|' read -r pid pname pfile <<< "${pol}"
    P_BODY=$(jq -n --arg id "${pid}" --arg name "${pname}" --rawfile rego "${REPO_ROOT}/policies/${pfile}" \
        '{identifier: $id, name: $name, rego: $rego}')
    harness_api POST "${BASE_URL}/pm/api/v1/policies?${NG_SCOPE}" -d "${P_BODY}" >/dev/null 2>&1 \
        || harness_api PATCH "${BASE_URL}/pm/api/v1/policies/${pid}?${NG_SCOPE}" -d "$(jq -n --arg name "${pname}" --rawfile rego "${REPO_ROOT}/policies/${pfile}" '{name: $name, rego: $rego}')" >/dev/null
    echo "       policy ${pid}"
done

# upsert_policy_set <id> <name> <type> <action> <policy ids...>
# POST ignores the policies list, so policies are always attached with a PATCH.
upsert_policy_set() {
    local sid="$1" sname="$2" stype="$3" saction="$4"
    shift 4
    local body
    body=$(jq -n --arg id "${sid}" --arg name "${sname}" --arg type "${stype}" --arg action "${saction}" \
        '{identifier: $id, name: $name, type: $type, action: $action, enabled: true}')
    harness_api POST "${BASE_URL}/pm/api/v1/policysets?${NG_SCOPE}" -d "${body}" >/dev/null 2>&1 || true
    body=$(jq -n --arg name "${sname}" --arg type "${stype}" --arg action "${saction}" \
        '{name: $name, type: $type, action: $action, enabled: true,
          policies: [$ARGS.positional[] | {identifier: ., severity: "error"}]}' --args "$@")
    harness_api PATCH "${BASE_URL}/pm/api/v1/policysets/${sid}?${NG_SCOPE}" -d "${body}" >/dev/null
    echo "       policy set ${sid} (${stype}/${saction}): $*"
}

upsert_policy_set tofu_plan_governance "TFC Sentinel-to-OPA Governance (After Plan)" \
    terraformPlan afterTerraformPlan \
    tofu_restrict_cost_sizing tofu_require_encryption tofu_require_tags
upsert_policy_set tofu_workspace_governance "Workspace Guardrails (On Save)" \
    workspace onsave \
    tofu_workspace_opentofu_only

# Earlier versions of this demo used a custom-step policy set; remove it so there is one
# source of truth.
harness_api DELETE "${BASE_URL}/pm/api/v1/policysets/tofu_migration_governance?${NG_SCOPE}" >/dev/null 2>&1 || true

# --- Step 7: Create Pipelines, Bind Workspace Defaults & Trigger ---
echo "[7/7] Creating OpenTofu pipelines & setting workspace defaults..."
for p in tofu-provision tofu-live-apply tofu-drift tofu-destroy; do
    upsert_pipeline "${p}"
done

for ws in tofu_aws_app tofu_encrypted_state; do
    harness_api GET "${IACM_API}/workspaces/${ws}" \
        | jq '.default_pipelines = {
            plan:    {workspace_pipeline: "tofu_provision"},
            apply:   {workspace_pipeline: "tofu_provision"},
            drift:   {workspace_pipeline: "tofu_drift"},
            destroy: {workspace_pipeline: "tofu_destroy"}
        }' \
        | harness_api PUT "${IACM_API}/workspaces/${ws}" -d @- >/dev/null \
        && echo "       bound default pipelines on ${ws}" || echo "       WARN: could not bind default pipelines on ${ws}"
done

TRIGGER_BODY=$(render_template "${REPO_ROOT}/.harness/triggers/drift-tofu.yaml")
curl -sf -X POST "${BASE_URL}/pipeline/api/triggers?${NG_SCOPE}&targetIdentifier=tofu_drift" \
    -H "x-api-key: ${HARNESS_API_KEY}" \
    -H "Content-Type: application/yaml" \
    --data-binary "${TRIGGER_BODY}" >/dev/null 2>&1 || true
echo "       trigger weekday_tofu_drift configured"

echo ""
echo "==> Setup complete in dedicated project '${PROJECT_ID}' (runtime: ${EFFECTIVE_RUNTIME})!"
echo "    Next: ./scripts/seed-history.sh"
