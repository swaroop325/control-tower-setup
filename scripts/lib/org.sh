#!/usr/bin/env bash
# AWS Organizations lookups and cross-account role assumption.
# Sourced by scripts/lib/init.sh. Compatible with macOS bash 3.2.

# --- Organizations lookups (empty output when missing) ---------------------
org_present() { aws organizations describe-organization >/dev/null 2>&1; }
root_id()     { aws organizations list-roots --query 'Roots[0].Id' --output text; }
ou_id() {  # ou_id <name> <parent-id>
  aws organizations list-organizational-units-for-parent --parent-id "$2" \
    --query "OrganizationalUnits[?Name=='$1'].Id | [0]" --output text | first_value
}
account_id_by_name() {
  aws organizations list-accounts --query "Accounts[?Name=='$1' && Status=='ACTIVE'].Id | [0]" --output text | first_value
}
policy_exists() {  # policy_exists <name> <TYPE>
  [[ -n "$(aws organizations list-policies --filter "$2" --query "Policies[?Name=='$1'].Id | [0]" --output text | first_value)" ]]
}
role_exists() { aws iam get-role --role-name "$1" >/dev/null 2>&1; }

# Pre-existing AWSControlTowerCloudTrailRole: Control Tower requires the AWS managed policy
# AWSControlTowerCloudTrailRolePolicy to be attached (an inline policy of the same name is not accepted).
ensure_cloudtrail_role_policy() {
  aws iam attach-role-policy --role-name AWSControlTowerCloudTrailRole \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSControlTowerCloudTrailRolePolicy \
    && log "CloudTrail role managed policy attached"
}
lz_arn() { aws controltower list-landing-zones --query 'landingZones[0].arn' --output text 2>/dev/null | first_value; }

# --- cross-account access --------------------------------------------------
# Runs the rest of the current shell as <role> in <account>. Use in a subshell:
#   ( assume_in "$ACCOUNT" ; aws ... )
assume_in() {
  local acct="$1" role="${2:-$EXEC_ROLE}" creds
  creds="$(aws sts assume-role --role-arn "arn:aws:iam::$acct:role/$role" --role-session-name cts-setup \
            --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)" \
    || die "cannot assume $role in $acct"
  read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN <<<"$creds"
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
}

# ou_ids_for_names <root-id> <comma-separated OU names>: IDs of those OUs under the root
# (names that do not exist are skipped).
ou_ids_for_names() {
  local n id out=""
  for n in $(echo "$2" | tr ',' ' '); do
    id="$(ou_id "$n" "$1")"; [[ -z "$id" ]] || out="${out:+$out,}$id"
  done
  echo "$out"
}

# target_ou_ids <root-id>: OUs that policies, controls and StackSets target (TARGET_OU_NAMES)
target_ou_ids() { ou_ids_for_names "$1" "$TARGET_OU_NAMES"; }

# alert_ou_ids <root-id>: OUs whose accounts forward critical events (ALERT_OU_NAMES)
alert_ou_ids() { ou_ids_for_names "$1" "$ALERT_OU_NAMES"; }
