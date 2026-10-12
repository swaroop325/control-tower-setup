#!/usr/bin/env bash
# CloudFormation helpers: stack status/outputs, deploy and delete that wait past CLI waiter limits.
# Sourced by scripts/lib/init.sh. Compatible with macOS bash 3.2.

stack_status() { aws cloudformation describe-stacks --stack-name "$1" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true; }
stack_exists() { local s; s="$(stack_status "$1")"; [[ -n "$s" && "$s" != "DELETE_COMPLETE" ]]; }
stack_output() { aws cloudformation describe-stacks --stack-name "$1" --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text; }

# cfn_deploy <stack> <template> [deploy args...]. Waits past the CLI waiter's
# 1-hour limit, so long operations (landing zone) still finish.
cfn_deploy() {
  local stack="$1" tpl="$2"; shift 2
  case "$(stack_status "$stack")" in
    ROLLBACK_COMPLETE|CREATE_FAILED|DELETE_FAILED)
      # A stack that never created successfully cannot be updated; it holds nothing worth keeping.
      warn "stack $stack is in $(stack_status "$stack") from a failed attempt; deleting it before retrying"
      aws cloudformation delete-stack --stack-name "$stack"
      aws cloudformation wait stack-delete-complete --stack-name "$stack" || die "could not delete failed stack $stack"
      ;;
  esac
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

# stack_param <stack> <ParameterKey>: the value the stack was last deployed with ("" if none).
stack_param() {
  aws cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Parameters[?ParameterKey=='$2'].ParameterValue" --output text | first_value
}

# stack_has_resource <stack> <LogicalId>: true if the stack currently owns that resource.
stack_has_resource() {
  local st
  st="$(aws cloudformation describe-stack-resource --stack-name "$1" --logical-resource-id "$2" \
        --query 'StackResourceDetail.ResourceStatus' --output text 2>/dev/null || true)"
  [[ -n "$st" && "$st" != "DELETE_COMPLETE" ]]
}
