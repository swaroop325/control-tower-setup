#!/usr/bin/env bash
# One-command, idempotent deployment of the whole landing zone.
#   scripts/deploy.sh [0|1|2|all]      (default: all)
#
#   0  foundation   org check, service access, Log Archive/Audit accounts, CT roles, landing zone
#   1  governance   OUs, Control Tower controls, SCP/RCP/tag policies, budgets
#   2  baseline     delegated admins, GuardDuty org-wide, account StackSet, Audit-account alerting
#
# Anything that already exists is detected and skipped. Settings come from the
# environment or config.env (see config.env.example). Run from the management account.
set -euo pipefail
. "$(dirname "$0")/lib.sh"

PHASE="${1:-all}"
aws sts get-caller-identity --query Arn --output text >/dev/null || die "AWS credentials not working"
MGMT_ID="$(aws sts get-caller-identity --query Account --output text)"
LZ_STACK=ct-landing-zone

# ------------------------------------------------------------------ layer 0
phase0() {
  if ! org_present; then
    [[ "${CREATE_ORG:-}" == "true" ]] || die "This account is not in an AWS Organization. Re-run with CREATE_ORG=true to create one (hard to undo)."
    log "creating organization (all features)"; aws organizations create-organization --feature-set ALL >/dev/null
  fi
  ROOT_ID="$(root_id)"; ORG_ID="$(aws organizations describe-organization --query Organization.Id --output text)"
  [[ "$(aws organizations describe-organization --query Organization.MasterAccountId --output text)" == "$MGMT_ID" ]] \
    || die "Run this from the organization's management account"

  if [[ -n "$(lz_arn)" ]]; then
    skip "Control Tower landing zone already exists ($(lz_arn))"
  else
    local lg au n=0 r sec_ou create_roles
    lg="$(account_id_by_name "$LOG_ARCHIVE_ACCOUNT_NAME")"; au="$(account_id_by_name "$AUDIT_ACCOUNT_NAME")"
    for r in AWSControlTowerAdmin AWSControlTowerCloudTrailRole AWSControlTowerStackSetRole AWSControlTowerConfigAggregatorRoleForOrganizations; do
      role_exists "$r" && n=$((n+1))
    done
    [[ $n -eq 0 || $n -eq 4 ]] || die "Only $n of the 4 Control Tower roles exist. Create or remove them so all four are consistent."
    [[ -z "$lg" && -z "$au" ]] || [[ -n "$lg" && -n "$au" ]] || die "Only one of the Log Archive ('$lg') / Audit ('$au') accounts exists."
    if [[ -z "$lg" ]] || stack_exists ct-prerequisites; then
      need LOG_ARCHIVE_EMAIL AUDIT_EMAIL
      if stack_exists ct-prerequisites; then   # re-run: keep whatever the stack was created with
        create_roles="$(aws cloudformation describe-stacks --stack-name ct-prerequisites --query "Stacks[0].Parameters[?ParameterKey=='CreateRoles'].ParameterValue" --output text)"
        sec_ou="$(aws cloudformation describe-stacks --stack-name ct-prerequisites --query "Stacks[0].Parameters[?ParameterKey=='ExistingSecurityOuId'].ParameterValue" --output text | sed 's/^None$//')"
      else
        if [[ $n -eq 0 ]]; then create_roles=true; else create_roles=false; skip "Control Tower service roles already exist (reused)"; fi
        sec_ou="$(ou_id "$SECURITY_OU_NAME" "$ROOT_ID")"
        [[ -z "$sec_ou" ]] || skip "reusing existing OU '$SECURITY_OU_NAME' ($sec_ou)"
      fi
      cfn_deploy ct-prerequisites layer0-foundation/prerequisites.yaml --capabilities CAPABILITY_NAMED_IAM \
        --parameter-overrides RootId="$ROOT_ID" SecurityOuName="$SECURITY_OU_NAME" ExistingSecurityOuId="$sec_ou" \
          CreateRoles="$create_roles" \
          LoggingAccountName="$LOG_ARCHIVE_ACCOUNT_NAME" LoggingAccountEmail="$LOG_ARCHIVE_EMAIL" \
          SecurityAccountName="$AUDIT_ACCOUNT_NAME" SecurityAccountEmail="$AUDIT_EMAIL"
      lg="$(stack_output ct-prerequisites LogArchiveAccountId)"; au="$(stack_output ct-prerequisites AuditAccountId)"
    else
      skip "Log Archive ($lg), Audit ($au) and the Control Tower roles already exist"
    fi
    cfn_deploy "$LZ_STACK" layer0-foundation/landing-zone.yaml \
      --parameter-overrides LogArchiveAccountId="$lg" AuditAccountId="$au" \
        GovernedRegions="$GOVERNED_REGIONS" LogRetentionDays="${LOG_RETENTION_DAYS:-1095}" \
        LandingZoneVersion="${LANDING_ZONE_VERSION:-4.0}"
  fi

  # Trusted access / policy types AFTER the landing zone (Config/CloudTrail access must not pre-exist).
  log "enabling trusted access and policy types"
  local svc
  for svc in member.org.stacksets.cloudformation.amazonaws.com guardduty.amazonaws.com sso.amazonaws.com \
             tagpolicies.tag.amazonaws.com backup.amazonaws.com ram.amazonaws.com; do
    aws organizations enable-aws-service-access --service-principal "$svc" 2>/dev/null || true
  done
  aws cloudformation activate-organizations-access 2>/dev/null || true
  local t
  for t in SERVICE_CONTROL_POLICY RESOURCE_CONTROL_POLICY TAG_POLICY DECLARATIVE_POLICY_EC2; do
    aws organizations enable-policy-type --root-id "$ROOT_ID" --policy-type "$t" >/dev/null 2>&1 || true
  done
}

# ------------------------------------------------------------------ layer 1
phase1() {
  ROOT_ID="$(root_id)"; ORG_ID="$(aws organizations describe-organization --query Organization.Id --output text)"
  local infra sand work prod uat have_stack=false ci cs cw cp cu
  stack_exists ct-ous && have_stack=true
  infra="$(ou_id Infrastructure "$ROOT_ID")"; sand="$(ou_id Sandbox "$ROOT_ID")"; work="$(ou_id Workloads "$ROOT_ID")"
  prod=""; uat=""
  [[ -n "$work" ]] && { prod="$(ou_id Prod "$work")"; uat="$(ou_id UAT "$work")"; }
  flag() { if [[ "$have_stack" == true || -z "$1" ]]; then echo true; else echo false; fi; }
  ci="$(flag "$infra")"; cs="$(flag "$sand")"; cw="$(flag "$work")"; cp="$(flag "$prod")"; cu="$(flag "$uat")"
  if [[ "$ci$cs$cw$cp$cu" == *true* ]]; then
    cfn_deploy ct-ous layer1-governance/organizational-units.yaml --parameter-overrides RootId="$ROOT_ID" \
      CreateInfrastructure="$ci" CreateSandbox="$cs" CreateWorkloads="$cw" CreateProd="$cp" CreateUat="$cu" \
      WorkloadsOuId="${work:-ou-0000-00000000}"
  else
    skip "Infrastructure, Sandbox, Workloads, Prod and UAT OUs already exist"
  fi
  infra="$(ou_id Infrastructure "$ROOT_ID")"; sand="$(ou_id Sandbox "$ROOT_ID")"; work="$(ou_id Workloads "$ROOT_ID")"
  local targets="$work,$sand,$infra"

  if [[ "${ENABLE_CONTROLS:-true}" == "true" ]]; then
    local ou ouid line id
    for ouid in $work $sand $infra; do
      ou="arn:aws:organizations::$MGMT_ID:ou/$ORG_ID/$ouid"
      while IFS='|' read -r id _; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        enable_control "$id" "$ou" || warn "control $id could not be enabled on $ouid (continuing)"
      done < "$REPO_ROOT/layer1-governance/controls.txt"
      if [[ "${REGION_DENY:-true}" == "true" ]]; then
        local regions; regions="$(echo "${ALLOWED_REGIONS:-$GOVERNED_REGIONS,us-east-1}" | tr ',' '\n' | sort -u | awk 'BEGIN{printf "["} {printf "%s\"%s\"", (NR>1?",":""), $0} END{printf "]"}')"
        enable_control ka8e3pkqefnjsxuyc26ji580 "$ou" "[{\"key\":\"AllowedRegions\",\"value\":$regions}]" \
          || warn "region-deny control not enabled on $ouid (continuing)"
      fi
    done
  fi

  local cd cpr cr ct cb ce
  if stack_exists ct-org-policies; then cd=true; cpr=true; cr=true; ct=true; cb=true; ce=true; else
    policy_exists deny-root-user-actions SERVICE_CONTROL_POLICY && cd=false || cd=true
    policy_exists protect-org-and-security-services SERVICE_CONTROL_POLICY && cpr=false || cpr=true
    policy_exists enforce-org-identity-perimeter RESOURCE_CONTROL_POLICY && cr=false || cr=true
    policy_exists standard-tags TAG_POLICY && ct=false || ct=true
    policy_exists protect-billing-settings SERVICE_CONTROL_POLICY && cb=false || cb=true
    policy_exists ec2-baseline DECLARATIVE_POLICY_EC2 && ce=false || ce=true
  fi
  [[ "${ENFORCE_EC2_DECLARATIVE:-true}" == "true" ]] || ce=false
  if [[ "$cd$cpr$cr$ct$cb$ce" == *true* ]]; then
    cfn_deploy ct-org-policies layer1-governance/policies/organization-policies.yaml --parameter-overrides \
      OrgId="$ORG_ID" TargetOuIds="$targets" AttachRcp="${ATTACH_RCP:-false}" \
      CreateDenyRoot="$cd" CreateProtectOrg="$cpr" CreateRcp="$cr" CreateTagPolicy="$ct" \
      CreateBilling="$cb" CreateEc2Declarative="$ce"
  else
    skip "organization policies already exist"
  fi

  if [[ -n "${ALERT_EMAIL:-}" ]]; then
    cfn_deploy ct-budgets layer1-governance/budgets.yaml --capabilities CAPABILITY_IAM --parameter-overrides \
      AlertEmail="$ALERT_EMAIL" MonthlyLimitUsd="${MONTHLY_BUDGET_USD:-500}" \
      EnableSpendDeny="${ENABLE_SPEND_DENY:-false}" TargetOuIds="$targets"
  else
    skip "budgets (set ALERT_EMAIL to enable)"
  fi
}

# ------------------------------------------------------------------ layer 2
phase2() {
  ROOT_ID="$(root_id)"
  local audit region work sand infra targets
  audit="$(account_id_by_name "$AUDIT_ACCOUNT_NAME")"; [[ -n "$audit" ]] || die "Audit account '$AUDIT_ACCOUNT_NAME' not found"
  work="$(ou_id Workloads "$ROOT_ID")"; sand="$(ou_id Sandbox "$ROOT_ID")"; infra="$(ou_id Infrastructure "$ROOT_ID")"
  targets="$work,$sand,$infra"

  # GuardDuty organization-wide (replaces the per-account detector StackSet).
  for region in $(echo "$GOVERNED_REGIONS" | tr ',' ' '); do
    if [[ "$(aws guardduty list-organization-admin-accounts --region "$region" --query "adminAccounts[?adminAccountId=='$audit'] | length(@)" --output text)" != "0" ]]; then
      skip "GuardDuty delegated admin already set in $region"
    else
      log "delegating GuardDuty admin to $audit in $region"
      aws guardduty enable-organization-admin-account --admin-account-id "$audit" --region "$region"
    fi
    ( assume_in "$audit"
      det="$(aws guardduty list-detectors --region "$region" --query 'DetectorIds[0]' --output text | sed 's/^None$//')"
      [[ -n "$det" ]] || det="$(aws guardduty create-detector --enable --region "$region" --query DetectorId --output text)"
      aws guardduty update-organization-configuration --detector-id "$det" --auto-enable-organization-members ALL --region "$region" )
  done

  if [[ "${ENABLE_SECURITY_HUB:-false}" == "true" ]]; then
    aws organizations enable-aws-service-access --service-principal securityhub.amazonaws.com 2>/dev/null || true
    for region in $(echo "$GOVERNED_REGIONS" | tr ',' ' '); do
      aws securityhub enable-organization-admin-account --admin-account-id "$audit" --region "$region" 2>/dev/null \
        && log "Security Hub delegated to $audit in $region" || skip "Security Hub delegation in $region (already set)"
    done
  else
    skip "Security Hub (ENABLE_SECURITY_HUB=true to enable)"
  fi

  # IAM Access Analyzer (organization, external access = free) delegated to the Audit account.
  aws organizations enable-aws-service-access --service-principal access-analyzer.amazonaws.com 2>/dev/null || true
  aws organizations register-delegated-administrator --account-id "$audit" \
    --service-principal access-analyzer.amazonaws.com 2>/dev/null || skip "Access Analyzer delegation already set"

  cfn_deploy ct-account-baseline layer2-baseline/account-baseline-stackset.yaml --capabilities CAPABILITY_NAMED_IAM \
    --parameter-overrides TargetOuIds="$targets" StackSetRegions="$GOVERNED_REGIONS" SecurityAccountId="$audit"

  if [[ "${USE_GUARDDUTY_STACKSET:-false}" == "true" ]]; then
    cfn_deploy ct-guardduty-detectors layer2-baseline/guardduty-detector-stackset.yaml --parameter-overrides TargetOuIds="$targets"
  fi

  # Alerting lives IN the Audit account (event bus + SNS + Access Analyzer).
  local org_id; org_id="$(aws organizations describe-organization --query Organization.Id --output text)"
  ( assume_in "$audit"
    cfn_deploy ct-security-account layer2-baseline/security-account.yaml --capabilities CAPABILITY_NAMED_IAM \
      --parameter-overrides ManagementAccountId="$MGMT_ID" NotificationEmail="${ALERT_EMAIL:-}" OrgId="$org_id" )

  # Critical-event forwarding: member accounts via StackSet, management account via a plain stack.
  # Home Region plus us-east-1 (global IAM / sign-in events are only delivered there).
  local ev_regions; ev_regions="$(echo "$GOVERNED_REGIONS,us-east-1" | tr ',' '\n' | sort -u | paste -sd, -)"
  stackset_ensure ct-event-alerts layer2-baseline/event-alerts.yaml "$targets" "$ev_regions" \
    ParameterKey=AuditAccountId,ParameterValue="$audit" ParameterKey=AuditBusRegion,ParameterValue="$HOME_REGION"
  for region in $(echo "$ev_regions" | tr ',' ' '); do
    AWS_DEFAULT_REGION="$region" cfn_deploy ct-event-alerts-mgmt layer2-baseline/event-alerts.yaml --capabilities CAPABILITY_NAMED_IAM \
      --parameter-overrides AuditAccountId="$audit" AuditBusRegion="$HOME_REGION"
  done

  if [[ "${HARDEN_ACCOUNTS:-true}" == "true" ]]; then "$REPO_ROOT/scripts/harden-accounts.sh"; fi
}

case "$PHASE" in
  0) phase0 ;; 1) phase1 ;; 2) phase2 ;;
  all) phase0; phase1; phase2 ;;
  *) die "Usage: $0 [0|1|2|all]" ;;
esac
log "done"
