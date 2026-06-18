#!/usr/bin/env bash
set -euo pipefail

export AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-test}"
export AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-test}"
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-1}"
export LS="${LS:-http://localhost.localstack.cloud:4566}"

export TMPDIR="${TMPDIR:-$HOME/localstack-tmp}"
export TMP="${TMP:-$TMPDIR}"
export TEMP="${TEMP:-$TMPDIR}"

ACCOUNT_ID="000000000000"
ROLE_NAME="lambda-role"
ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ROLE_NAME}"
TABLE_NAME="TrialCache"
API_NAME="trial-api-dev"
STAGE_NAME="dev"
DYNAMODB_ENDPOINT="${DYNAMODB_ENDPOINT:-http://localhost.localstack.cloud:4566}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
DETAIL_DIR="${DETAIL_DIR:-${REPO_ROOT}/lambdas/trial-detail}"
SEARCH_DIR="${SEARCH_DIR:-${REPO_ROOT}/lambdas/trial-search}"

awsls() {
  aws --endpoint-url "$LS" "$@"
}

require_dir() {
  local dir="$1"
  local label="$2"

  if [[ ! -d "$dir" ]]; then
    echo "Missing $label directory: $dir"
    echo "Create it first, then rerun this script."
    exit 1
  fi
}

package_lambda() {
  local dir="$1"
  local label="$2"

  require_dir "$dir" "$label"

  if [[ ! -f "$dir/handler.js" ]]; then
    echo "Missing $label handler: $dir/handler.js"
    exit 1
  fi

  if [[ ! -d "$dir/node_modules" ]]; then
    echo "Missing $label dependencies. Installing npm packages..."
    (cd "$dir" && npm ci)
  fi

  echo "Packaging $label..."
  (cd "$dir" && zip -rq function.zip handler.js package.json package-lock.json node_modules)
}

upsert_lambda() {
  local function_name="$1"
  local dir="$2"
  local timeout="${3:-20}"

  if awsls lambda get-function --function-name "$function_name" >/dev/null 2>&1; then
    echo "Updating Lambda: $function_name"
    awsls lambda update-function-code \
      --function-name "$function_name" \
      --zip-file "fileb://${dir}/function.zip" >/dev/null

    awsls lambda update-function-configuration \
      --function-name "$function_name" \
      --timeout "$timeout" \
      --environment "Variables={TRIAL_CACHE_TABLE=${TABLE_NAME},DYNAMODB_ENDPOINT=${DYNAMODB_ENDPOINT}}" >/dev/null
  else
    echo "Creating Lambda: $function_name"
    awsls lambda create-function \
      --function-name "$function_name" \
      --runtime nodejs20.x \
      --role "$ROLE_ARN" \
      --handler handler.handler \
      --zip-file "fileb://${dir}/function.zip" \
      --timeout "$timeout" \
      --environment "Variables={TRIAL_CACHE_TABLE=${TABLE_NAME},DYNAMODB_ENDPOINT=${DYNAMODB_ENDPOINT}}" >/dev/null
  fi
}

resource_id_for_path() {
  local rest_api_id="$1"
  local path="$2"

  awsls apigateway get-resources \
    --rest-api-id "$rest_api_id" \
    --query "items[?path=='${path}'].id | [0]" \
    --output text
}

ensure_method_and_integration() {
  local rest_api_id="$1"
  local resource_id="$2"
  local function_name="$3"

  awsls apigateway put-method \
    --rest-api-id "$rest_api_id" \
    --resource-id "$resource_id" \
    --http-method GET \
    --authorization-type NONE >/dev/null 2>&1 || true

  awsls apigateway put-integration \
    --rest-api-id "$rest_api_id" \
    --resource-id "$resource_id" \
    --http-method GET \
    --type AWS_PROXY \
    --integration-http-method POST \
    --uri "arn:aws:apigateway:${AWS_DEFAULT_REGION}:lambda:path/2015-03-31/functions/arn:aws:lambda:${AWS_DEFAULT_REGION}:${ACCOUNT_ID}:function:${function_name}/invocations" >/dev/null
}

add_lambda_permission() {
  local function_name="$1"
  local statement_id="$2"
  local source_arn="$3"

  awsls lambda add-permission \
    --function-name "$function_name" \
    --statement-id "$statement_id" \
    --action lambda:InvokeFunction \
    --principal apigateway.amazonaws.com \
    --source-arn "$source_arn" >/dev/null 2>&1 || true
}

mkdir -p "$TMPDIR"
chmod 700 "$TMPDIR"

echo "Checking LocalStack at $LS..."
curl -fsS "$LS/_localstack/health" >/dev/null

echo "Packaging Lambda artifacts..."
package_lambda "$DETAIL_DIR" "detail Lambda"
package_lambda "$SEARCH_DIR" "search Lambda"

if awsls iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  echo "IAM role exists: $ROLE_NAME"
else
  echo "Creating IAM role: $ROLE_NAME"
  awsls iam create-role \
    --role-name "$ROLE_NAME" \
    --assume-role-policy-document '{
      "Version": "2012-10-17",
      "Statement": [
        {
          "Effect": "Allow",
          "Principal": { "Service": "lambda.amazonaws.com" },
          "Action": "sts:AssumeRole"
        }
      ]
    }' >/dev/null
fi

if awsls dynamodb describe-table --table-name "$TABLE_NAME" >/dev/null 2>&1; then
  echo "DynamoDB table exists: $TABLE_NAME"
else
  echo "Creating DynamoDB table: $TABLE_NAME"
  awsls dynamodb create-table \
    --table-name "$TABLE_NAME" \
    --attribute-definitions AttributeName=nctId,AttributeType=S \
    --key-schema AttributeName=nctId,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST >/dev/null
fi

echo "Enabling DynamoDB TTL on expiresAt..."
awsls dynamodb update-time-to-live \
  --table-name "$TABLE_NAME" \
  --time-to-live-specification "Enabled=true,AttributeName=expiresAt" >/dev/null 2>&1 || true

echo "Attaching IAM policy for DynamoDB cache access..."
awsls iam put-role-policy \
  --role-name "$ROLE_NAME" \
  --policy-name TrialCacheAccess \
  --policy-document "{
    \"Version\": \"2012-10-17\",
    \"Statement\": [
      {
        \"Effect\": \"Allow\",
        \"Action\": [
          \"dynamodb:GetItem\",
          \"dynamodb:PutItem\",
          \"dynamodb:UpdateItem\",
          \"dynamodb:DeleteItem\",
          \"dynamodb:Scan\",
          \"dynamodb:DescribeTable\"
        ],
        \"Resource\": \"arn:aws:dynamodb:${AWS_DEFAULT_REGION}:${ACCOUNT_ID}:table/${TABLE_NAME}\"
      },
      {
        \"Effect\": \"Allow\",
        \"Action\": [
          \"logs:CreateLogGroup\",
          \"logs:CreateLogStream\",
          \"logs:PutLogEvents\"
        ],
        \"Resource\": \"*\"
      }
    ]
  }" >/dev/null

upsert_lambda "trial-detail-dev" "$DETAIL_DIR" 20
upsert_lambda "trial-search-dev" "$SEARCH_DIR" 20

REST_API_ID="$(awsls apigateway get-rest-apis \
  --query "items[?name=='${API_NAME}'].id | [0]" \
  --output text)"

if [[ -z "$REST_API_ID" || "$REST_API_ID" == "None" ]]; then
  echo "Creating API Gateway REST API: $API_NAME"
  REST_API_ID="$(awsls apigateway create-rest-api \
    --name "$API_NAME" \
    --query "id" \
    --output text)"
else
  echo "API Gateway REST API exists: $API_NAME ($REST_API_ID)"
fi

ROOT_ID="$(resource_id_for_path "$REST_API_ID" "/")"
TRIALS_ID="$(resource_id_for_path "$REST_API_ID" "/trials")"

if [[ -z "$TRIALS_ID" || "$TRIALS_ID" == "None" ]]; then
  echo "Creating API resource: /trials"
  TRIALS_ID="$(awsls apigateway create-resource \
    --rest-api-id "$REST_API_ID" \
    --parent-id "$ROOT_ID" \
    --path-part trials \
    --query "id" \
    --output text)"
fi

TRIAL_ID="$(resource_id_for_path "$REST_API_ID" "/trials/{nctId}")"

if [[ -z "$TRIAL_ID" || "$TRIAL_ID" == "None" ]]; then
  echo "Creating API resource: /trials/{nctId}"
  TRIAL_ID="$(awsls apigateway create-resource \
    --rest-api-id "$REST_API_ID" \
    --parent-id "$TRIALS_ID" \
    --path-part "{nctId}" \
    --query "id" \
    --output text)"
fi

echo "Connecting GET /trials to trial-search-dev..."
ensure_method_and_integration "$REST_API_ID" "$TRIALS_ID" "trial-search-dev"

echo "Connecting GET /trials/{nctId} to trial-detail-dev..."
ensure_method_and_integration "$REST_API_ID" "$TRIAL_ID" "trial-detail-dev"

echo "Allowing API Gateway to invoke Lambdas..."
add_lambda_permission \
  "trial-search-dev" \
  "apigateway-trial-search" \
  "arn:aws:execute-api:${AWS_DEFAULT_REGION}:${ACCOUNT_ID}:${REST_API_ID}/*/GET/trials"

add_lambda_permission \
  "trial-detail-dev" \
  "apigateway-trial-detail" \
  "arn:aws:execute-api:${AWS_DEFAULT_REGION}:${ACCOUNT_ID}:${REST_API_ID}/*/GET/trials/*"

echo "Deploying API Gateway stage: $STAGE_NAME"
awsls apigateway create-deployment \
  --rest-api-id "$REST_API_ID" \
  --stage-name "$STAGE_NAME" >/dev/null

API_BASE_URL="http://${REST_API_ID}.execute-api.localhost.localstack.cloud:4566/${STAGE_NAME}"

echo
echo "LocalStack trial API is ready."
echo
echo "REST_API_ID=${REST_API_ID}"
echo "API_BASE_URL=${API_BASE_URL}"
echo
echo "Try:"
echo "curl \"${API_BASE_URL}/trials?search=sickle&pageSize=5\""
echo "curl \"${API_BASE_URL}/trials/NCT06351462\""
