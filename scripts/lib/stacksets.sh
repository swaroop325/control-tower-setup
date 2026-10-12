#!/usr/bin/env bash
# Service-managed StackSets driven from the CLI.
# Sourced by scripts/lib/init.sh. Compatible with macOS bash 3.2.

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
