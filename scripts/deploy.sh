#!/bin/bash
# scripts/deploy.sh
# Deploys DynamoDB + Lambda + API Gateway to AWS.
# Run once after setup.sh. Re-run anytime to push Lambda code updates.
#
# Usage:
#   bash scripts/deploy.sh [region]
#
set -e

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'

ok()      { printf "  ${GREEN}ok${RESET}    $*\n"; }
err()     { printf "  ${RED}error${RESET}  $*\n"; exit 1; }
warn()    { printf "  ${YELLOW}warn${RESET}   $*\n"; }
note()    { printf "  ${BLUE}--${RESET}     $*\n"; }
header()  { printf "\n${BOLD}==> $*${RESET}\n"; }
step()    { printf "\n${BOLD}:: $*${RESET}\n"; }

cd "$(dirname "$0")/.."

# ── Load .env ──────────────────────────────────────────────────────────────────
[ -f .env ] && export $(grep -v '^#' .env | grep -v '^$' | xargs 2>/dev/null) || true

REGION="${1:-${AWS_REGION:-us-east-1}}"
TABLE_NAME="findmy-locations"
LAMBDA_NAME="findmy-receiver"
API_NAME="findmy-api"
ROLE_NAME="findmy-lambda-role"

echo -e "${BOLD}"
echo "╔══════════════════════════════════════════╗"
echo "║  bleeper :: deploy                       ║"
echo "╚══════════════════════════════════════════╝"
echo -e "${RESET}"
echo "  Region : $REGION"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text) \
    || err "AWS CLI not configured. Run: bash scripts/setup.sh"
echo "  Account: $ACCOUNT_ID"

# ── DynamoDB ───────────────────────────────────────────────────────────────────
header "[1/5] DynamoDB"

aws dynamodb create-table \
    --table-name "$TABLE_NAME" \
    --attribute-definitions \
        AttributeName=device_name,AttributeType=S \
        AttributeName=sort_key,AttributeType=S \
    --key-schema \
        AttributeName=device_name,KeyType=HASH \
        AttributeName=sort_key,KeyType=RANGE \
    --billing-mode PAY_PER_REQUEST \
    --region "$REGION" \
    --output text > /dev/null 2>&1 \
    && ok "Table '$TABLE_NAME' created." \
    || ok "Table '$TABLE_NAME' already exists."

aws dynamodb update-time-to-live \
    --table-name "$TABLE_NAME" \
    --time-to-live-specification "Enabled=true,AttributeName=ttl" \
    --region "$REGION" \
    --output text > /dev/null 2>&1 || true
ok "TTL enabled."

# ── IAM Role ───────────────────────────────────────────────────────────────────
header "[2/5] IAM Role"

TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}'

ROLE_ARN=$(aws iam create-role \
    --role-name "$ROLE_NAME" \
    --assume-role-policy-document "$TRUST" \
    --query "Role.Arn" --output text 2>/dev/null) \
|| ROLE_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query "Role.Arn" --output text)

ok "Role: $ROLE_ARN"

aws iam attach-role-policy \
    --role-name "$ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole \
    2>/dev/null || true

aws iam put-role-policy \
    --role-name "$ROLE_NAME" \
    --policy-name "findmy-dynamodb" \
    --policy-document "{
        \"Version\":\"2012-10-17\",
        \"Statement\":[{
            \"Effect\":\"Allow\",
            \"Action\":[\"dynamodb:PutItem\",\"dynamodb:GetItem\",\"dynamodb:Query\",\"dynamodb:Scan\"],
            \"Resource\":\"arn:aws:dynamodb:$REGION:$ACCOUNT_ID:table/$TABLE_NAME\"
        }]
    }" 2>/dev/null || true

ok "Policies attached. Waiting for IAM propagation..."
sleep 10

# ── Lambda ─────────────────────────────────────────────────────────────────────
header "[3/5] Lambda"

ZIP="$(mktemp).zip"
(cd aws/lambda && zip -q "$ZIP" lambda_handler.py)
ok "Packaged lambda_handler.py"

LAMBDA_ARN="arn:aws:lambda:$REGION:$ACCOUNT_ID:function:$LAMBDA_NAME"

# Wait for Lambda to be ready
wait_for_lambda() {
    local waited=0
    printf "  Waiting for Lambda to be ready"
    until aws lambda get-function-configuration \
        --function-name "$LAMBDA_NAME" \
        --region "$REGION" \
        --query "LastUpdateStatus" \
        --output text 2>/dev/null | grep -qE "^Successful$|^null$"; do
        printf "."
        sleep 3
        waited=$((waited + 3))
        if [ $waited -ge 60 ]; then
            printf "\n"
            err "Lambda timed out waiting to be ready."
        fi
    done
    printf "\n"
}

if aws lambda get-function --function-name "$LAMBDA_NAME" --region "$REGION" &>/dev/null; then
    wait_for_lambda
    aws lambda update-function-code \
        --function-name "$LAMBDA_NAME" \
        --zip-file "fileb://$ZIP" \
        --region "$REGION" --output text > /dev/null
    wait_for_lambda
    aws lambda update-function-configuration \
        --function-name "$LAMBDA_NAME" \
        --environment "Variables={DYNAMODB_TABLE=$TABLE_NAME}" \
        --region "$REGION" --output text > /dev/null
    ok "Lambda updated."
else
    aws lambda create-function \
        --function-name "$LAMBDA_NAME" \
        --runtime python3.12 \
        --role "$ROLE_ARN" \
        --handler lambda_handler.handler \
        --zip-file "fileb://$ZIP" \
        --timeout 30 \
        --memory-size 256 \
        --environment "Variables={DYNAMODB_TABLE=$TABLE_NAME}" \
        --region "$REGION" --output text > /dev/null
    ok "Lambda created."
fi
rm -f "$ZIP"

# ── API Gateway ────────────────────────────────────────────────────────────────
header "[4/5] API Gateway"

EXISTING_API=$(aws apigatewayv2 get-apis \
    --region "$REGION" \
    --query "Items[?Name=='$API_NAME'].ApiId" \
    --output text)

if [ -n "$EXISTING_API" ] && [ "$EXISTING_API" != "None" ]; then
    API_ID="$EXISTING_API"
    ok "API already exists: $API_ID"
else
    API_ID=$(aws apigatewayv2 create-api \
        --name "$API_NAME" \
        --protocol-type HTTP \
        --region "$REGION" \
        --query "ApiId" --output text)
    ok "API created: $API_ID"

    INTEGRATION_ID=$(aws apigatewayv2 create-integration \
        --api-id "$API_ID" \
        --integration-type AWS_PROXY \
        --integration-uri "$LAMBDA_ARN" \
        --payload-format-version "2.0" \
        --region "$REGION" \
        --query "IntegrationId" --output text)

    aws apigatewayv2 create-route \
        --api-id "$API_ID" \
        --route-key "POST /location" \
        --target "integrations/$INTEGRATION_ID" \
        --region "$REGION" --output text > /dev/null

    aws apigatewayv2 create-stage \
        --api-id "$API_ID" \
        --stage-name prod \
        --auto-deploy \
        --region "$REGION" --output text > /dev/null

    aws lambda add-permission \
        --function-name "$LAMBDA_NAME" \
        --statement-id "apigw-$(date +%s)" \
        --action lambda:InvokeFunction \
        --principal apigateway.amazonaws.com \
        --source-arn "arn:aws:execute-api:$REGION:$ACCOUNT_ID:$API_ID/*" \
        --region "$REGION" --output text > /dev/null
fi

API_URL="https://${API_ID}.execute-api.${REGION}.amazonaws.com/prod/location"

# ── Save to .env ───────────────────────────────────────────────────────────────
header "[5/5] Saving config"

if grep -q "^AWS_ENDPOINT=" .env 2>/dev/null; then
    sed -i.bak "s|^AWS_ENDPOINT=.*|AWS_ENDPOINT=$API_URL|" .env && rm -f .env.bak
    sed -i.bak "s|^AWS_REGION=.*|AWS_REGION=$REGION|" .env && rm -f .env.bak
else
    echo "AWS_ENDPOINT=$API_URL" >> .env
    echo "AWS_REGION=$REGION"   >> .env
fi
ok ".env updated."

# ── Summary + auto keygen ──────────────────────────────────────────────────────
printf "\n"
printf "${GREEN}${BOLD}Deploy complete.${RESET}\n"
printf "\n"
printf "  DynamoDB : $TABLE_NAME  ($REGION)\n"
printf "  Lambda   : $LAMBDA_NAME\n"
printf "  Endpoint : $API_URL\n"
printf "\n"