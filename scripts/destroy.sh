#!/usr/bin/env bash
# Tear down in reverse order of deploy.sh (layers 2 -> 1, and optionally 0). Usage: scripts/destroy.sh [--yes]
#   DESTROY_LANDING_ZONE=true   also delete the Control Tower landing zone + prerequisites (30-60 min)
# Never touched: the Organization, retained accounts (Log Archive, Audit), the Security OU,
# OUs that still contain accounts, other security-service delegations.
set -euo pipefail
. "$(dirname "$0")/lib/init.sh"

aws sts get-caller-identity --query Arn --output text >/dev/null || die "AWS credentials not working"
MGMT_ID="$(aws sts get-caller-identity --query Account --output text)"

echo "This will delete: the layer 2 stacks, budgets, org policies, tagged controls, OUs${DESTROY_LANDING_ZONE:+ (landing zone only if DESTROY_LANDING_ZONE=true)}."
if [[ "${1:-}" != "--yes" ]]; then
  read -r -p "Type 'destroy' to continue: " ans; [[ "$ans" == "destroy" ]] || die "Aborted."
fi

org_present || { log "no organization; nothing to remove"; exit 0; }
ROOT_ID="$(root_id)"; ORG_ID="$(aws organizations describe-organization --query Organization.Id --output text)"
audit="$(account_id_by_name "$AUDIT_ACCOUNT_NAME")"
targets="$(target_ou_ids "$ROOT_ID")"
ev_regions="$(csv_unique "$GOVERNED_REGIONS,$GLOBAL_SERVICES_REGION")"

# ---- layer 2 ----
if [[ -n "$audit" ]]; then
  ( assume_in "$audit" 2>/dev/null && cfn_delete "$STACK_SECURITY_ACCOUNT" ) || warn "could not clean $STACK_SECURITY_ACCOUNT in the Audit account"
fi
cfn_delete "$STACK_GUARDDUTY"
cfn_delete "$STACK_ACCOUNT_BASELINE"
alerts="$(alert_ou_ids "$ROOT_ID")"
[[ -z "$alerts" ]] || stackset_destroy "$STACKSET_EVENT_ALERTS" "$alerts" "$ev_regions"
for region in $(echo "$ev_regions" | tr ',' ' '); do AWS_DEFAULT_REGION="$region" cfn_delete "$STACK_EVENT_ALERTS_MGMT"; done
if [[ -n "$audit" ]]; then
  aws organizations deregister-delegated-administrator --account-id "$audit" \
    --service-principal access-analyzer.amazonaws.com 2>/dev/null && log "removed Access Analyzer delegation" || true
  for region in $(echo "$GOVERNED_REGIONS" | tr ',' ' '); do
    # Only undo a Security Hub delegation that points at Audit; the hubs and standards stay.
    if [[ "$(securityhub_admin "$region")" == "$audit" ]]; then
      aws securityhub disable-organization-admin-account --admin-account-id "$audit" --region "$region" \
        && log "removed Security Hub delegation in $region" || true
    fi
    aws guardduty disable-organization-admin-account --admin-account-id "$audit" --region "$region" 2>/dev/null \
      && log "removed GuardDuty delegation in $region" || true
  done
fi

# ---- layer 1 ----
cfn_delete "$STACK_BUDGETS"
cfn_delete "$STACK_ORG_POLICIES"
for ouid in $(echo "$targets" | tr ',' ' '); do
  disable_managed_controls "arn:aws:organizations::$MGMT_ID:ou/$ORG_ID/$ouid"
done
if stack_exists "$STACK_OUS"; then
  cfn_delete "$STACK_OUS" || warn "OU stack not deleted: move or close accounts in the OUs first, then re-run"
fi

# ---- layer 0 (opt-in) ----
if [[ "$DESTROY_LANDING_ZONE" == "true" ]]; then
  cfn_delete "$STACK_LANDING_ZONE"
  cfn_delete "$STACK_PREREQUISITES"
else
  skip "landing zone kept (DESTROY_LANDING_ZONE=true to remove)"
fi
log "teardown finished"
