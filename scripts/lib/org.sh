#!/usr/bin/env bash
# AWS Organizations lookups and cross-account role assumption.
# Sourced by scripts/lib/init.sh. Compatible with macOS bash 3.2.

# --- Organizations lookups (empty output when missing) ---------------------
org_present() { aws organizations describe-organization >/dev/null 2>&1; }
root_id()     { aws organizations list-roots --query 'Roots[0].Id' --output text; }
ou_id() {  # ou_id <name> <parent-id>
  aws organizations list-organizational-units-for-parent --parent-id "$2" \
    --query "OrganizationalUnits[?Name=='$1'].Id | [0]" --output text | sed 's/^None$//'
}
account_id_by_name() {
  aws organizations list-accounts --query "Accounts[?Name=='$1' && Status=='ACTIVE'].Id | [0]" --output text | sed 's/^None$//'
}
policy_exists() {  # policy_exists <name> <TYPE>
  [[ -n "$(aws organizations list-policies --filter "$2" --query "Policies[?Name=='$1'].Id | [0]" --output text | sed 's/^None$//')" ]]
}
role_exists() { aws iam get-role --role-name "$1" >/dev/null 2>&1; }
lz_arn() { aws controltower list-landing-zones --query 'landingZones[0].arn' --output text 2>/dev/null | sed 's/^None$//'; }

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

# target_ou_ids <root-id>: comma-separated IDs of the OUs that policies/StackSets target
# (Workloads, Sandbox, Infrastructure by default; missing ones are dropped).
target_ou_ids() {
  local n id out=""
  for n in "$OU_WORKLOADS_NAME" "$OU_SANDBOX_NAME" "$OU_INFRASTRUCTURE_NAME"; do
    id="$(ou_id "$n" "$1")"; [[ -z "$id" ]] || out="${out:+$out,}$id"
  done
  echo "$out"
}

# ensure_cloudtrail_role_policy: Control Tower landing zone 4.x creates the log group
# aws-controltower/CloudTrailLogs-<suffix>. Roles created by older setups only allow the exact
# name "CloudTrailLogs", which makes CloudTrail reject the trail ("InvalidCloudWatchLogsLogGroupArn").
ensure_cloudtrail_role_policy() {
  local pol cur
  pol="$(aws iam list-attached-role-policies --role-name AWSControlTowerCloudTrailRole \
         --query 'AttachedPolicies[?PolicyName==`AWSControlTowerCloudTrailRolePolicy`].PolicyArn | [0]' --output text | sed 's/^None$//')"
  if [[ -z "$pol" ]]; then pol="$(aws iam list-role-policies --role-name AWSControlTowerCloudTrailRole --query 'PolicyNames[0]' --output text | sed 's/^None$//')"; [[ -z "$pol" ]] || warn "CloudTrail role uses an inline policy ($pol); check it allows aws-controltower/CloudTrailLogs*"; return 0; fi
  cur="$(aws iam get-policy-version --policy-arn "$pol" \
         --version-id "$(aws iam get-policy --policy-arn "$pol" --query Policy.DefaultVersionId --output text)" \
         --query PolicyVersion.Document --output json | tr -d '[:space:]')"
  if [[ "$cur" == *'CloudTrailLogs*:*'* ]]; then skip "CloudTrail role policy already covers suffixed log groups"; return 0; fi
  log "widening $pol to aws-controltower/CloudTrailLogs*"
  # IAM keeps at most 5 versions: drop the oldest non-default one when full.
  if [[ "$(aws iam list-policy-versions --policy-arn "$pol" --query 'length(Versions)' --output text)" -ge 5 ]]; then
    aws iam delete-policy-version --policy-arn "$pol" --version-id \
      "$(aws iam list-policy-versions --policy-arn "$pol" --query 'sort_by(Versions[?!IsDefaultVersion],&CreateDate)[0].VersionId' --output text)"
  fi
  aws iam create-policy-version --policy-arn "$pol" --set-as-default --policy-document \
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["logs:CreateLogStream","logs:PutLogEvents"],"Resource":"arn:aws:logs:*:*:log-group:aws-controltower/CloudTrailLogs*:*"}]}' >/dev/null
}
