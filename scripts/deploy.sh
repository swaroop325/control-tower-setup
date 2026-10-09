#!/usr/bin/env bash
# Deploy layers in order. Usage: scripts/deploy.sh [1|2|3|all]   (default: all)
# Required env vars (per layer) are checked before anything is deployed.
#   Layer 1: ROOT_ID TARGET_OU_ARN ORG_ID TARGET_OU_ID
#   Layer 2: TARGET_OU_IDS (comma-separated) SECURITY_ACCOUNT_ID MGMT_ACCOUNT_ID
#   Layer 3: VPC_ID PUBLIC_SUBNET_IDS PRIVATE_SUBNET_IDS  (comma-separated subnets)
set -euo pipefail
cd "$(dirname "$0")/.."
LAYER="${1:-all}"
DEPLOY="aws cloudformation deploy --no-fail-on-empty-changeset"

need() { for v in "$@"; do [[ -n "${!v:-}" ]] || { echo "Missing env var: $v" >&2; exit 1; }; done; }

aws sts get-caller-identity >/dev/null || { echo "AWS credentials not working" >&2; exit 1; }

layer1() {
  need ROOT_ID TARGET_OU_ARN ORG_ID TARGET_OU_ID
  $DEPLOY --template-file layer1-governance/organizational-units.yaml --stack-name ct-ous \
    --parameter-overrides RootId="$ROOT_ID"
  $DEPLOY --template-file layer1-governance/guardrails.yaml --stack-name ct-guardrails \
    --parameter-overrides TargetOuArn="$TARGET_OU_ARN"
  $DEPLOY --template-file layer1-governance/policies/organization-policies.yaml --stack-name ct-org-policies \
    --parameter-overrides OrgId="$ORG_ID" TargetOuId="$TARGET_OU_ID"
}

layer2() {
  need TARGET_OU_IDS SECURITY_ACCOUNT_ID MGMT_ACCOUNT_ID
  $DEPLOY --template-file layer2-baseline/account-baseline-stackset.yaml --stack-name ct-account-baseline \
    --capabilities CAPABILITY_NAMED_IAM \
    --parameter-overrides TargetOuIds="$TARGET_OU_IDS" SecurityAccountId="$SECURITY_ACCOUNT_ID"
  $DEPLOY --template-file layer2-baseline/security-account.yaml --stack-name ct-security-account \
    --capabilities CAPABILITY_NAMED_IAM \
    --parameter-overrides ManagementAccountId="$MGMT_ACCOUNT_ID"
  $DEPLOY --template-file layer2-baseline/guardduty-detector-stackset.yaml --stack-name ct-guardduty-detectors \
    --parameter-overrides TargetOuIds="$TARGET_OU_IDS"
}

layer3() {
  need VPC_ID PUBLIC_SUBNET_IDS PRIVATE_SUBNET_IDS
  $DEPLOY --template-file layer3-workload/application-stack.yaml --stack-name "${APP_STACK:-app-prod}" \
    --capabilities CAPABILITY_NAMED_IAM \
    --parameter-overrides VpcId="$VPC_ID" PublicSubnetIds="$PUBLIC_SUBNET_IDS" PrivateSubnetIds="$PRIVATE_SUBNET_IDS"
}

case "$LAYER" in
  1) layer1 ;; 2) layer2 ;; 3) layer3 ;;
  all) layer1; layer2; layer3 ;;
  *) echo "Usage: $0 [1|2|3|all]" >&2; exit 1 ;;
esac
