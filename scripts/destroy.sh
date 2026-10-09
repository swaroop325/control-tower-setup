#!/usr/bin/env bash
# Tear down in reverse order of deploy.sh (layers 2 -> 1, and optionally 0). Usage: scripts/destroy.sh [--yes]
#   DESTROY_LANDING_ZONE=true   also delete the Control Tower landing zone + service roles (30-60 min)
# Never touched: the Organization, retained accounts (Log Archive, Audit), the Security OU,
# OUs that still contain accounts, security-service delegations beyond GuardDuty.
set -euo pipefail
. "$(dirname "$0")/lib.sh"

aws sts get-caller-identity --query Arn --output text >/dev/null || die "AWS credentials not working"
MGMT_ID="$(aws sts get-caller-identity --query Account --output text)"

echo "This will delete: the layer 2 stacks, budgets, org policies, tagged controls, OUs${DESTROY_LANDING_ZONE:+, the landing zone}."
if [[ "${1:-}" != "--yes" ]]; then
  read -r -p "Type 'destroy' to continue: " ans; [[ "$ans" == "destroy" ]] || die "Aborted."
fi

org_present || { log "no organization; nothing more to remove"; exit 0; }
ROOT_ID="$(root_id)"; ORG_ID="$(aws organizations describe-organization --query Organization.Id --output text)"
audit="$(account_id_by_name "$AUDIT_ACCOUNT_NAME")"

# ---- layer 2 ----
if [[ -n "$audit" ]] && ( assume_in "$audit" 2>/dev/null ); then
  ( assume_in "$audit"; cfn_delete ct-security-account )
fi
cfn_delete ct-guardduty-detectors
cfn_delete ct-account-baseline
_targets="$(for n in Workloads Sandbox Infrastructure; do ou_id "$n" "$ROOT_ID"; done | paste -sd, -)"
_ev_regions="$(echo "$GOVERNED_REGIONS,us-east-1" | tr ',' '\n' | sort -u | paste -sd, -)"
[[ -z "$_targets" ]] || stackset_destroy ct-event-alerts "$_targets" "$_ev_regions"
for region in $(echo "$_ev_regions" | tr ',' ' '); do AWS_DEFAULT_REGION="$region" cfn_delete ct-event-alerts-mgmt; done
aws organizations deregister-delegated-administrator --account-id "${audit:-0}" \
  --service-principal access-analyzer.amazonaws.com 2>/dev/null && log "removed Access Analyzer delegation" || true
if [[ -n "$audit" ]]; then
  for region in $(echo "$GOVERNED_REGIONS" | tr ',' ' '); do
    aws guardduty disable-organization-admin-account --admin-account-id "$audit" --region "$region" 2>/dev/null \
      && log "removed GuardDuty delegation in $region" || true
  done
fi

# ---- layer 1 ----
cfn_delete ct-budgets
cfn_delete ct-org-policies
for name in Workloads Sandbox Infrastructure; do
  ouid="$(ou_id "$name" "$ROOT_ID")"; [[ -n "$ouid" ]] || continue
  disable_managed_controls "arn:aws:organizations::$MGMT_ID:ou/$ORG_ID/$ouid"
done
if stack_exists ct-ous; then
  cfn_delete ct-ous || warn "OU stack not deleted: move or close accounts in the OUs first, then re-run"
fi

# ---- layer 0 (opt-in) ----
if [[ "${DESTROY_LANDING_ZONE:-}" == "true" ]]; then
  cfn_delete ct-landing-zone
  cfn_delete ct-prerequisites
else
  skip "landing zone kept (DESTROY_LANDING_ZONE=true to remove)"
fi
log "teardown finished"
