#!/usr/bin/env bash
# Security Hub: delegate administration to the Audit account, enable chosen standards there,
# auto-enable for new org accounts, associate existing accounts, optional cross-region aggregation.
# Sourced by scripts/lib/init.sh. Compatible with macOS bash 3.2.
#
# Note: Security Hub returns AdminAccounts[].AccountId (capitalised); JMESPath is case-sensitive.

# securityhub_admin <region>: current delegated admin account ID ("" if none)
securityhub_admin() {
  aws securityhub list-organization-admin-accounts --region "$1" \
    --query 'AdminAccounts[0].AccountId' --output text | first_value
}

# _securityhub_standard_args <region>: "StandardsArn=... StandardsArn=..." for SECURITYHUB_STANDARDS
_securityhub_standard_args() {
  local s out=""
  for s in $(echo "$SECURITYHUB_STANDARDS" | tr ',' ' '); do
    out="$out StandardsArn=arn:aws:securityhub:$1::$s"
  done
  echo "$out"
}

# Runs INSIDE the Audit account (call under assume_in).
# _securityhub_configure_admin <region> <member-details...>   (details: AccountId=..,Email=..)
_securityhub_configure_admin() {
  local region="$1"; shift
  local stds
  if ! aws securityhub describe-hub --region "$region" >/dev/null 2>&1; then
    log "enabling Security Hub in the Audit account ($region)"
    aws securityhub enable-security-hub --region "$region" --no-enable-default-standards \
      --control-finding-generator SECURITY_CONTROL >/dev/null
  fi
  stds="$(_securityhub_standard_args "$region")"
  # shellcheck disable=SC2086
  [[ -z "${stds// /}" ]] || aws securityhub batch-enable-standards --region "$region" \
    --standards-subscription-requests $stds >/dev/null

  # New organization accounts get Security Hub (and the default standards) automatically.
  if [[ "$SECURITYHUB_AUTO_ENABLE" == "true" ]]; then
    aws securityhub update-organization-configuration --region "$region" --auto-enable \
      --auto-enable-standards "$SECURITYHUB_AUTO_ENABLE_STANDARDS" \
      --organization-configuration ConfigurationType=LOCAL >/dev/null \
      || warn "could not set Security Hub auto-enable in $region"
  fi

  # Existing accounts: associate them as members (organization accounts need no invitation).
  if [[ $# -gt 0 ]]; then
    aws securityhub create-members --region "$region" --account-details "$@" >/dev/null \
      || warn "create-members reported issues in $region (some accounts may already be members)"
  fi

  # Cross-region finding aggregation, in the home Region only.
  if [[ "$SECURITYHUB_AGGREGATE" == "true" && "$region" == "$HOME_REGION" ]]; then
    local others; others="$(echo "$GOVERNED_REGIONS" | tr ',' '\n' | grep -vx "$HOME_REGION" | paste -sd' ' -)"
    if [[ -z "$(aws securityhub list-finding-aggregators --region "$region" \
                 --query 'FindingAggregators[0].FindingAggregatorArn' --output text | first_value)" ]]; then
      if [[ -n "$others" ]]; then
        log "creating Security Hub finding aggregator in $region for: $others"
        # shellcheck disable=SC2086
        aws securityhub create-finding-aggregator --region "$region" \
          --region-linking-mode SPECIFIED_REGIONS --regions $others >/dev/null
      else skip "Security Hub aggregation (only one governed Region)"; fi
    else skip "Security Hub finding aggregator already exists"; fi
  fi
}

# securityhub_setup <audit-account-id>
securityhub_setup() {
  local audit="$1" region cur i details=()
  aws organizations enable-aws-service-access --service-principal securityhub.amazonaws.com 2>/dev/null || true

  # Member details for every active account except the admin itself.
  while IFS=$'\t' read -r id email; do
    [[ -z "$id" || "$id" == "$audit" ]] && continue
    details+=("AccountId=$id,Email=$email")
  done < <(aws organizations list-accounts --query "Accounts[?Status=='ACTIVE'].[Id,Email]" --output text)

  for region in $(echo "$GOVERNED_REGIONS" | tr ',' ' '); do
    cur="$(securityhub_admin "$region")"
    if [[ "$cur" == "$audit" ]]; then
      skip "Security Hub delegated admin already set to $audit in $region"
    else
      if [[ -n "$cur" ]]; then
        [[ "$SECURITYHUB_REPLACE_ADMIN" == "true" ]] \
          || die "Security Hub in $region already has delegated admin $cur. Only one is allowed. Set SECURITYHUB_REPLACE_ADMIN=true to replace it with $audit (the old admin keeps its own hub and standards)."
        warn "replacing Security Hub delegated admin $cur with $audit in $region"
        aws securityhub disable-organization-admin-account --admin-account-id "$cur" --region "$region"
        for i in 1 2 3 4 5 6; do [[ -z "$(securityhub_admin "$region")" ]] && break; sleep 5; done
      else
        log "delegating Security Hub admin to $audit in $region"
      fi
      aws securityhub enable-organization-admin-account --admin-account-id "$audit" --region "$region"
    fi
    ( assume_in "$audit"; _securityhub_configure_admin "$region" ${details[@]+"${details[@]}"} )
  done
}
