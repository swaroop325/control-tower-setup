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
