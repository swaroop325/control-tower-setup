#!/usr/bin/env bash
# Tear down in reverse order: layer 3 -> 2 -> 1. Usage: scripts/destroy.sh [--yes]
# Does NOT: delete the Control Tower landing zone, undo security-service
# delegations, delete OUs that still contain accounts, or delete RDS snapshots.
set -euo pipefail

APP_STACK="${APP_STACK:-app-prod}"
STACKS=("$APP_STACK" ct-guardduty-detectors ct-security-account ct-account-baseline \
        ct-org-policies ct-guardrails ct-ous)

aws sts get-caller-identity --query Arn --output text || { echo "AWS credentials not working" >&2; exit 1; }
echo "Will delete (in order): ${STACKS[*]}"
if [[ "${1:-}" != "--yes" ]]; then
  read -r -p "Type 'destroy' to continue: " ans
  [[ "$ans" == "destroy" ]] || { echo "Aborted."; exit 1; }
fi

for s in "${STACKS[@]}"; do
  if ! aws cloudformation describe-stacks --stack-name "$s" >/dev/null 2>&1; then
    echo "-- $s: not found, skipping"; continue
  fi
  echo "-- deleting $s"
  aws cloudformation delete-stack --stack-name "$s"
  aws cloudformation wait stack-delete-complete --stack-name "$s" || {
    echo "!! $s failed to delete. Events:" >&2
    aws cloudformation describe-stack-events --stack-name "$s" \
      --query "StackEvents[?contains(ResourceStatus,'FAILED')].[LogicalResourceId,ResourceStatusReason]" --output text >&2
    exit 1
  }
done

echo "Done. Manual follow-ups: leftover RDS final snapshot (aws rds describe-db-snapshots --snapshot-type manual),"
echo "security-service delegations, and OUs that still hold accounts."
