#!/usr/bin/env bash
# Shared helpers for deploy.sh / destroy.sh. Compatible with macOS bash 3.2.
# Everything here is idempotent: look first, act only when something is missing.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TAG_KEY=ManagedBy
TAG_VALUE=control-tower-setup

[[ -f "$REPO_ROOT/config.env" ]] && set -a && . "$REPO_ROOT/config.env" && set +a

HOME_REGION="${HOME_REGION:-$(aws configure get region 2>/dev/null || true)}"
: "${HOME_REGION:?Set HOME_REGION (or configure a default AWS region)}"
export AWS_DEFAULT_REGION="$HOME_REGION" AWS_PAGER=""
GOVERNED_REGIONS="${GOVERNED_REGIONS:-$HOME_REGION}"
LOG_ARCHIVE_ACCOUNT_NAME="${LOG_ARCHIVE_ACCOUNT_NAME:-Log Archive}"
AUDIT_ACCOUNT_NAME="${AUDIT_ACCOUNT_NAME:-Audit}"
SECURITY_OU_NAME="${SECURITY_OU_NAME:-Security}"
EXEC_ROLE="${EXEC_ROLE:-AWSControlTowerExecution}"

log()  { printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
skip() { printf '\033[1;33m[skip]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;31m[warn]\033[0m %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }
need() { local v; for v in "$@"; do [[ -n "${!v:-}" ]] || die "Missing required setting: $v (export it or put it in config.env)"; done; }

stack_status() { aws cloudformation describe-stacks --stack-name "$1" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true; }
stack_exists() { local s; s="$(stack_status "$1")"; [[ -n "$s" && "$s" != "DELETE_COMPLETE" ]]; }
stack_output() { aws cloudformation describe-stacks --stack-name "$1" --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text; }

# cfn_deploy <stack> <template> [deploy args...]. Waits past the CLI waiter's
# 1-hour limit, so long operations (landing zone) still finish.
cfn_deploy() {
  local stack="$1" tpl="$2"; shift 2
  log "deploying stack $stack"
  if ! aws cloudformation deploy --no-fail-on-empty-changeset --stack-name "$stack" \
         --template-file "$REPO_ROOT/$tpl" --tags "$TAG_KEY=$TAG_VALUE" "$@"; then
    local st; st="$(stack_status "$stack")"
    while [[ "$st" == *_IN_PROGRESS ]]; do sleep 60; st="$(stack_status "$stack")"; done
    case "$st" in CREATE_COMPLETE|UPDATE_COMPLETE) ;; *)
      aws cloudformation describe-stack-events --stack-name "$stack" \
        --query "StackEvents[?contains(ResourceStatus,'FAILED')].[LogicalResourceId,ResourceStatusReason]" --output text >&2
      die "stack $stack ended in $st";;
    esac
  fi
}

cfn_delete() {
  local stack="$1"
  stack_exists "$stack" || { skip "stack $stack not found"; return 0; }
  log "deleting stack $stack"
  aws cloudformation delete-stack --stack-name "$stack"
  local st; st="$(stack_status "$stack")"
  while [[ "$st" == *_IN_PROGRESS ]]; do sleep 30; st="$(stack_status "$stack")"; done
  if [[ -n "$st" && "$st" != "DELETE_COMPLETE" ]]; then
    aws cloudformation describe-stack-events --stack-name "$stack" \
      --query "StackEvents[?contains(ResourceStatus,'FAILED')].[LogicalResourceId,ResourceStatusReason]" --output text >&2
    die "stack $stack ended in $st"
  fi
}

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

# --- Control Tower controls ------------------------------------------------
# enable_control <control-id> <ou-arn> [parameters-json]; skips if already enabled.
enable_control() {
  local id="$1" ou="$2" params="${3:-}" arn="arn:aws:controlcatalog:::control/$1" op st
  local ec
  ec="$(aws controltower list-enabled-controls --target-identifier "$ou" \
        --query "enabledControls[?controlIdentifier=='$arn'].arn | [0]" --output text | sed 's/^None$//')"
  if [[ -n "$ec" ]]; then
    # Already enabled. If parameters were given and differ (e.g. the allowed-regions list
    # changed), update them in place instead of silently keeping the old value.
    if [[ -n "$params" ]]; then
      local cur
      cur="$(aws controltower get-enabled-control --enabled-control-identifier "$ec" \
             --query 'enabledControlDetails.parameters' --output json)"
      if python3 -I -c '
import json,sys
norm=lambda l: sorted((p["key"], json.dumps(p["value"], sort_keys=True)) for p in (l or []))
sys.exit(0 if norm(json.loads(sys.argv[1]))==norm(json.loads(sys.argv[2])) else 1)' "$cur" "$params"; then
        skip "control $id already enabled on $ou with the same parameters"; return 0
      fi
      log "updating parameters of control $id on $ou"
      op="$(aws controltower update-enabled-control --enabled-control-identifier "$ec" --parameters "$params" \
            --query operationIdentifier --output text)" || return 1
      while :; do
        st="$(aws controltower get-control-operation --operation-identifier "$op" --query 'controlOperation.status' --output text)"
        case "$st" in SUCCEEDED) return 0;; FAILED) warn "update of $id failed"; return 1;; esac
        sleep 10
      done
    fi
    skip "control $id already enabled on $ou"; return 0
  fi
  log "enabling control $id on $ou"
  if [[ -n "$params" ]]; then
    op="$(aws controltower enable-control --control-identifier "$arn" --target-identifier "$ou" \
          --parameters "$params" --tags "$TAG_KEY=$TAG_VALUE" --query operationIdentifier --output text)" || return 1
  else
    op="$(aws controltower enable-control --control-identifier "$arn" --target-identifier "$ou" \
          --tags "$TAG_KEY=$TAG_VALUE" --query operationIdentifier --output text)" || return 1
  fi
  while :; do
    st="$(aws controltower get-control-operation --operation-identifier "$op" --query 'controlOperation.status' --output text)"
    case "$st" in
      SUCCEEDED) return 0;;
      FAILED) warn "control $id failed: $(aws controltower get-control-operation --operation-identifier "$op" --query 'controlOperation.statusMessage' --output text)"; return 1;;
    esac
    sleep 10
  done
}

# disable_managed_controls <ou-arn>: disables only controls this repo enabled (tagged).
disable_managed_controls() {
  local ou="$1" ec op st v
  for ec in $(aws controltower list-enabled-controls --target-identifier "$ou" --query 'enabledControls[].arn' --output text); do
    v="$(aws controltower list-tags-for-resource --resource-arn "$ec" --query "tags.\"$TAG_KEY\"" --output text 2>/dev/null | sed 's/^None$//')"
    [[ "$v" == "$TAG_VALUE" ]] || continue
    log "disabling control $ec"
    op="$(aws controltower disable-control --enabled-control-identifier "$ec" --query operationIdentifier --output text)" || continue
    while :; do
      st="$(aws controltower get-control-operation --operation-identifier "$op" --query 'controlOperation.status' --output text)"
      [[ "$st" == SUCCEEDED || "$st" == FAILED ]] && break; sleep 10
    done
    [[ "$st" == FAILED ]] && warn "disabling $ec failed"
  done
  return 0
}

# --- service-managed StackSets driven by the CLI ----------------------------
# Used where the same template must ALSO run as a plain stack in the management
# account (service-managed StackSets skip the management account).
wait_stackset_op() {  # wait_stackset_op <stackset> <operation-id>
  local st
  while :; do
    st="$(aws cloudformation describe-stack-set-operation --stack-set-name "$1" --operation-id "$2" --query 'StackSetOperation.Status' --output text)"
    case "$st" in SUCCEEDED) return 0;; FAILED|STOPPED) warn "StackSet $1 operation $st"; return 1;; esac
    sleep 15
  done
}

# stackset_ensure <name> <template> <ou-ids-csv> <regions-csv> [ParameterKey=..,ParameterValue=.. ...]
stackset_ensure() {
  local name="$1" tpl="$2" ous="$3" regions="$4"; shift 4
  if aws cloudformation describe-stack-set --stack-set-name "$name" >/dev/null 2>&1; then
    aws cloudformation update-stack-set --stack-set-name "$name" --template-body "file://$REPO_ROOT/$tpl" \
      --capabilities CAPABILITY_NAMED_IAM ${1:+--parameters "$@"} >/dev/null 2>&1 || true
  else
    log "creating StackSet $name"
    aws cloudformation create-stack-set --stack-set-name "$name" --template-body "file://$REPO_ROOT/$tpl" \
      --permission-model SERVICE_MANAGED --auto-deployment Enabled=true,RetainStacksOnAccountRemoval=false \
      --capabilities CAPABILITY_NAMED_IAM --tags "Key=$TAG_KEY,Value=$TAG_VALUE" ${1:+--parameters "$@"} >/dev/null
  fi
  local op
  op="$(aws cloudformation create-stack-instances --stack-set-name "$name" \
        --deployment-targets "OrganizationalUnitIds=$ous" --regions $(echo "$regions" | tr ',' ' ') \
        --query OperationId --output text 2>/dev/null || true)"
  [[ -n "$op" && "$op" != "None" ]] && wait_stackset_op "$name" "$op" || skip "StackSet $name instances already in place"
}

stackset_destroy() {  # stackset_destroy <name> <ou-ids-csv> <regions-csv>
  local name="$1" op
  aws cloudformation describe-stack-set --stack-set-name "$name" >/dev/null 2>&1 || { skip "StackSet $name not found"; return 0; }
  log "deleting StackSet $name"
  op="$(aws cloudformation delete-stack-instances --stack-set-name "$name" \
        --deployment-targets "OrganizationalUnitIds=$2" --regions $(echo "$3" | tr ',' ' ') --no-retain-stacks \
        --query OperationId --output text 2>/dev/null || true)"
  [[ -n "$op" && "$op" != "None" ]] && wait_stackset_op "$name" "$op" || true
  aws cloudformation delete-stack-set --stack-set-name "$name" || warn "StackSet $name still has instances; delete them first"
}
