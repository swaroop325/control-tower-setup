#!/usr/bin/env bash
# Applies the account-level settings that have no CloudFormation resource, to every
# active account in the organization (or just the account IDs you pass):
#   - IAM password policy (PASSWORD_MIN_LENGTH / PASSWORD_MAX_AGE_DAYS / PASSWORD_REUSE_PREVENTION; 0 days = no expiry)
#   - S3 account-level Block Public Access
#   - EBS encryption by default in every governed region
# Idempotent and safe to re-run, e.g. after new accounts are vended or on an existing
# workload account:   scripts/harden-accounts.sh 123456789012
# Accounts without the AWSControlTowerExecution role (not enrolled) are skipped with a warning.
set -euo pipefail
. "$(dirname "$0")/lib/init.sh"

MGMT_ID="$(aws sts get-caller-identity --query Account --output text)"

harden_current() {  # runs in whatever account the credentials point at
  local acct region
  acct="$(aws sts get-caller-identity --query Account --output text)"
  aws iam update-account-password-policy --minimum-password-length "$PASSWORD_MIN_LENGTH" --require-symbols \
    --require-numbers --require-uppercase-characters --require-lowercase-characters \
    --max-password-age "$PASSWORD_MAX_AGE_DAYS" --password-reuse-prevention "$PASSWORD_REUSE_PREVENTION" \
    --allow-users-to-change-password
  aws s3control put-public-access-block --account-id "$acct" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  for region in $(echo "$GOVERNED_REGIONS" | tr ',' ' '); do
    aws ec2 enable-ebs-encryption-by-default --region "$region" >/dev/null
  done
  log "hardened $acct"
}

if [[ $# -gt 0 ]]; then ACCOUNTS="$*"
else ACCOUNTS="$(aws organizations list-accounts --query "Accounts[?Status=='ACTIVE'].Id" --output text)"; fi

for acct in $ACCOUNTS; do
  if [[ "$acct" == "$MGMT_ID" ]]; then harden_current
  else ( assume_in "$acct" 2>/dev/null && harden_current ) || warn "skipped $acct (cannot assume $EXEC_ROLE)"; fi
done
