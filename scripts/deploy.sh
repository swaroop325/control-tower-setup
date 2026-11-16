#!/usr/bin/env bash
# One-command, idempotent deployment of the whole landing zone.
#   scripts/deploy.sh [0|1|2|all]      (default: all)
#
#   0  foundation   org check, Log Archive/Audit accounts, CT roles, landing zone, trusted access
#   1  governance   OUs, Control Tower controls, SCP/RCP/tag/EC2 policies, budgets
#   2  baseline     delegated admins, GuardDuty org-wide, StackSets, Audit-account alerting, hardening
#
# Anything that already exists is detected and skipped. All names and tunables live in
# config/defaults.env; override them in config.env or the environment (see config.env.example).
# Run from the Organizations management account.
set -euo pipefail
. "$(dirname "$0")/lib/init.sh"

PHASE="${1:-all}"
aws sts get-caller-identity --query Arn --output text >/dev/null || die "AWS credentials not working"
MGMT_ID="$(aws sts get-caller-identity --query Account --output text)"
require_org() {
  org_present || die "This account is not in an AWS Organization (layer 0 creates one only with CREATE_ORG=true)."
  ROOT_ID="$(root_id)"; ORG_ID="$(aws organizations describe-organization --query Organization.Id --output text)"
}

# ------------------------------------------------------------------ layer 0
phase0() {
  if ! org_present; then
    [[ "$CREATE_ORG" == "true" ]] || die "This account is not in an AWS Organization. Re-run with CREATE_ORG=true to create one (hard to undo)."
    log "creating organization (all features)"; aws organizations create-organization --feature-set ALL >/dev/null
  fi
  require_org
  [[ "$(aws organizations describe-organization --query Organization.MasterAccountId --output text)" == "$MGMT_ID" ]] \
    || die "Run this from the organization's management account"

  if [[ -n "$(lz_arn)" ]]; then
    skip "Control Tower landing zone already exists ($(lz_arn))"
  else
    local lg au n=0 r sec_ou create_roles mk_lg mk_au
    lg="$(account_id_by_name "$LOG_ARCHIVE_ACCOUNT_NAME")"; au="$(account_id_by_name "$AUDIT_ACCOUNT_NAME")"
    for r in AWSControlTowerAdmin AWSControlTowerCloudTrailRole AWSControlTowerStackSetRole AWSControlTowerConfigAggregatorRoleForOrganizations; do
      role_exists "$r" && n=$((n+1))
    done
    [[ $n -eq 0 || $n -eq 4 ]] || die "Only $n of the 4 Control Tower roles exist. Create or remove them so all four are consistent."
    if stack_exists "$STACK_PREREQUISITES"; then   # re-run: keep whatever the stack was created with
      create_roles="$(stack_param "$STACK_PREREQUISITES" CreateRoles)"
      sec_ou="$(stack_param "$STACK_PREREQUISITES" ExistingSecurityOuId)"
      mk_lg="$(stack_param "$STACK_PREREQUISITES" CreateLogArchive)"; mk_au="$(stack_param "$STACK_PREREQUISITES" CreateAudit)"
    else
      # Create only what is missing: each account and the roles are detected independently.
      if [[ $n -eq 0 ]]; then create_roles=true; else create_roles=false; skip "Control Tower service roles already exist (reused)"; ensure_cloudtrail_role_policy; fi
      sec_ou="$(ou_id "$SECURITY_OU_NAME" "$ROOT_ID")"
      [[ -z "$sec_ou" ]] || skip "reusing existing OU '$SECURITY_OU_NAME' ($sec_ou)"
      if [[ -z "$lg" ]]; then mk_lg=true; else mk_lg=false; skip "Log Archive account already exists ($lg)"; fi
      if [[ -z "$au" ]]; then mk_au=true; else mk_au=false; skip "Audit account already exists ($au)"; fi
    fi
    [[ "$mk_lg" != true ]] || need LOG_ARCHIVE_EMAIL
    [[ "$mk_au" != true ]] || need AUDIT_EMAIL
    if [[ "$create_roles" == true || "$mk_lg" == true || "$mk_au" == true ]] || stack_exists "$STACK_PREREQUISITES"; then
      cfn_deploy "$STACK_PREREQUISITES" layer0-foundation/prerequisites.yaml --capabilities CAPABILITY_NAMED_IAM \
        --parameter-overrides RootId="$ROOT_ID" SecurityOuName="$SECURITY_OU_NAME" ExistingSecurityOuId="$sec_ou" \
          CreateRoles="$create_roles" CreateLogArchive="$mk_lg" CreateAudit="$mk_au" \
          LoggingAccountName="$LOG_ARCHIVE_ACCOUNT_NAME" LoggingAccountEmail="${LOG_ARCHIVE_EMAIL:-}" \
          SecurityAccountName="$AUDIT_ACCOUNT_NAME" SecurityAccountEmail="${AUDIT_EMAIL:-}"
      [[ "$mk_lg" != true ]] || lg="$(stack_output "$STACK_PREREQUISITES" LogArchiveAccountId)"
      [[ "$mk_au" != true ]] || au="$(stack_output "$STACK_PREREQUISITES" AuditAccountId)"
    else
      skip "Log Archive ($lg), Audit ($au) and the Control Tower roles already exist"
    fi
    [[ -n "$lg" && -n "$au" ]] || die "Could not resolve the Log Archive ('$lg') and Audit ('$au') account IDs"
    cfn_deploy "$STACK_LANDING_ZONE" layer0-foundation/landing-zone.yaml \
      --parameter-overrides LogArchiveAccountId="$lg" AuditAccountId="$au" \
        GovernedRegions="$GOVERNED_REGIONS" LogRetentionDays="$LOG_RETENTION_DAYS" \
        AccessLogRetentionDays="$ACCESS_LOG_RETENTION_DAYS" LandingZoneVersion="$LANDING_ZONE_VERSION" \
        EnableAccessManagement="$ENABLE_ACCESS_MANAGEMENT" EnableBackup="$ENABLE_BACKUP"
  fi

  # Trusted access / policy types AFTER the landing zone (Config access must not pre-exist).
  log "enabling trusted access and policy types"
  local svc t
  for svc in member.org.stacksets.cloudformation.amazonaws.com guardduty.amazonaws.com sso.amazonaws.com \
             tagpolicies.tag.amazonaws.com backup.amazonaws.com ram.amazonaws.com; do
    aws organizations enable-aws-service-access --service-principal "$svc" 2>/dev/null || true
  done
  aws cloudformation activate-organizations-access 2>/dev/null || true
  for t in SERVICE_CONTROL_POLICY RESOURCE_CONTROL_POLICY TAG_POLICY DECLARATIVE_POLICY_EC2; do
    aws organizations enable-policy-type --root-id "$ROOT_ID" --policy-type "$t" >/dev/null 2>&1 || true
  done
}

# ------------------------------------------------------------------ layer 1
phase1() {
  require_org
  local infra sand work prod uat ci cs cw cp cu n cid
  infra="$(ou_id "$OU_INFRASTRUCTURE_NAME" "$ROOT_ID")"; sand="$(ou_id "$OU_SANDBOX_NAME" "$ROOT_ID")"
  work="$(ou_id "$OU_WORKLOADS_NAME" "$ROOT_ID")"
  prod=""; uat=""
  [[ -z "$work" ]] || { prod="$(ou_id "$OU_PROD_NAME" "$work")"; uat="$(ou_id "$OU_UAT_NAME" "$work")"; }
  # Create an OU only if it is missing, or if our own stack already owns it (so an update keeps it).
  # An OU that exists but was made elsewhere is left alone, even when the stack exists.
  flag() {  # flag <existing-ou-id> <LogicalId>
    if [[ -z "$1" ]]; then echo true
    elif stack_exists "$STACK_OUS" && stack_has_resource "$STACK_OUS" "$2"; then echo true
    else echo false; fi
  }
  ci="$(flag "$infra" InfrastructureOU)"; cs="$(flag "$sand" SandboxOU)"; cw="$(flag "$work" WorkloadsOU)"
  cp="$(flag "$prod" ProdOU)"; cu="$(flag "$uat" UatOU)"
  if [[ "$CREATE_OUS" != "true" ]]; then
    skip "OU creation disabled (CREATE_OUS=false): using only the OUs that already exist"
  elif [[ "$ci$cs$cw$cp$cu" == *true* ]]; then
    cfn_deploy "$STACK_OUS" layer1-governance/organizational-units.yaml --parameter-overrides RootId="$ROOT_ID" \
      InfrastructureOuName="$OU_INFRASTRUCTURE_NAME" SandboxOuName="$OU_SANDBOX_NAME" WorkloadsOuName="$OU_WORKLOADS_NAME" \
      ProdOuName="$OU_PROD_NAME" UatOuName="$OU_UAT_NAME" \
      CreateInfrastructure="$ci" CreateSandbox="$cs" CreateWorkloads="$cw" CreateProd="$cp" CreateUat="$cu" \
      WorkloadsOuId="${work:-ou-0000-00000000}"
  else
    skip "$OU_INFRASTRUCTURE_NAME, $OU_SANDBOX_NAME, $OU_WORKLOADS_NAME, $OU_PROD_NAME and $OU_UAT_NAME OUs already exist"
  fi
  local targets; targets="$(target_ou_ids "$ROOT_ID")"
  if [[ -z "$targets" ]]; then
    warn "none of the target OUs ($TARGET_OU_NAMES) exist; skipping controls, policies and budget deny. Create them or set TARGET_OU_NAMES."
    return 0
  fi

  # Child OUs (Prod, UAT) inherit controls from Workloads but must be registered themselves
  # before accounts can be enrolled into them.
  if [[ "$ENABLE_CONTROLS" == "true" ]]; then
    work="$(ou_id "$OU_WORKLOADS_NAME" "$ROOT_ID")"
    for n in "$OU_PROD_NAME" "$OU_UAT_NAME"; do
      cid="$(ou_id "$n" "$work")"; [[ -z "$cid" ]] && continue
      ensure_ou_baseline "arn:aws:organizations::$MGMT_ID:ou/$ORG_ID/$cid" || warn "OU $n is not registered with Control Tower"
    done
  fi

  if [[ "$ENABLE_CONTROLS" == "true" ]]; then
    local ou ouid id
    for ouid in $(echo "$targets" | tr ',' ' '); do
      ou="arn:aws:organizations::$MGMT_ID:ou/$ORG_ID/$ouid"
      ensure_ou_baseline "$ou" || warn "OU $ouid is not registered with Control Tower; detective controls on it will be refused"
      while IFS='|' read -r id _; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        enable_control "$id" "$ou" || warn "control $id could not be enabled on $ouid (continuing)"
      done < "$REPO_ROOT/layer1-governance/controls.txt"
      if [[ "$REGION_DENY" == "true" ]]; then
        enable_control "$REGION_DENY_CONTROL_ID" "$ou" \
          "[{\"key\":\"AllowedRegions\",\"value\":$(csv_to_json_list "$ALLOWED_REGIONS")}]" \
          || warn "region-deny control not enabled on $ouid (continuing)"
      fi
    done
  fi

  local cd cpr cr ct cb ce
  if stack_exists "$STACK_ORG_POLICIES"; then cd=true; cpr=true; cr=true; ct=true; cb=true; ce=true; else
    policy_exists "$POLICY_DENY_ROOT" SERVICE_CONTROL_POLICY && cd=false || cd=true
    policy_exists "$POLICY_PROTECT_ORG" SERVICE_CONTROL_POLICY && cpr=false || cpr=true
    policy_exists "$POLICY_RCP" RESOURCE_CONTROL_POLICY && cr=false || cr=true
    policy_exists "$POLICY_TAGS" TAG_POLICY && ct=false || ct=true
    policy_exists "$POLICY_BILLING" SERVICE_CONTROL_POLICY && cb=false || cb=true
    policy_exists "$POLICY_EC2" DECLARATIVE_POLICY_EC2 && ce=false || ce=true
  fi
  [[ "$ENFORCE_EC2_DECLARATIVE" == "true" ]] || ce=false
  if [[ "$cd$cpr$cr$ct$cb$ce" == *true* ]]; then
    cfn_deploy "$STACK_ORG_POLICIES" layer1-governance/policies/organization-policies.yaml --parameter-overrides \
      OrgId="$ORG_ID" TargetOuIds="$targets" AttachRcp="$ATTACH_RCP" \
      DenyRootPolicyName="$POLICY_DENY_ROOT" ProtectOrgPolicyName="$POLICY_PROTECT_ORG" RcpPolicyName="$POLICY_RCP" \
      TagPolicyName="$POLICY_TAGS" BillingPolicyName="$POLICY_BILLING" Ec2PolicyName="$POLICY_EC2" \
      CreateDenyRoot="$cd" CreateProtectOrg="$cpr" CreateRcp="$cr" CreateTagPolicy="$ct" \
      CreateBilling="$cb" CreateEc2Declarative="$ce"
  else
    skip "organization policies already exist"
  fi

  if [[ "$ENABLE_BUDGETS" != "true" ]]; then
    skip "budgets and cost alerts (ENABLE_BUDGETS=true to deploy; an existing $STACK_BUDGETS stack is left untouched)"
  elif [[ -z "${ALERT_EMAIL:-}" ]]; then
    die "ENABLE_BUDGETS=true needs ALERT_EMAIL (who should receive the alerts)"
  else
    # One SERVICE-dimension anomaly monitor is allowed per account: reuse one that already exists,
    # unless our own stack created it (then keep managing it).
    local mon=""
    if ! stack_has_resource "$STACK_BUDGETS" CostAnomalyMonitor; then
      # Cost Explorer is a global service served from us-east-1 only.
      mon="$(aws ce get-anomaly-monitors --region us-east-1 \
             --query "AnomalyMonitors[?MonitorType=='DIMENSIONAL' && MonitorDimension=='SERVICE'].MonitorArn | [0]" \
             --output text | first_value)"
      [[ -z "$mon" ]] || skip "reusing existing cost anomaly monitor ($mon)"
    fi
    cfn_deploy "$STACK_BUDGETS" layer1-governance/budgets.yaml --capabilities CAPABILITY_IAM --parameter-overrides \
      AlertEmail="$ALERT_EMAIL" MonthlyLimitUsd="$MONTHLY_BUDGET_USD" AnomalyThresholdUsd="$ANOMALY_THRESHOLD_USD" \
      ExistingAnomalyMonitorArn="$mon" EnableSpendDeny="$ENABLE_SPEND_DENY" TargetOuIds="$targets" \
      AlertLowPercent="$BUDGET_ALERT_LOW_PERCENT" AlertMidPercent="$BUDGET_ALERT_MID_PERCENT" AlertHighPercent="$BUDGET_ALERT_HIGH_PERCENT"
  fi
}

# ------------------------------------------------------------------ layer 2
phase2() {
  require_org
  local audit region targets ev_regions cur_admin
  audit="$(account_id_by_name "$AUDIT_ACCOUNT_NAME")"; [[ -n "$audit" ]] || die "Audit account '$AUDIT_ACCOUNT_NAME' not found"
  targets="$(target_ou_ids "$ROOT_ID")"

  # GuardDuty organization-wide (replaces the per-account detector StackSet).
  for region in $(echo "$GOVERNED_REGIONS" | tr ',' ' '); do
    # NB: GuardDuty returns AdminAccounts/AdminAccountId (capitalised); JMESPath is case-sensitive.
    cur_admin="$(aws guardduty list-organization-admin-accounts --region "$region" \
                 --query 'AdminAccounts[0].AdminAccountId' --output text | first_value)"
    if [[ "$cur_admin" == "$audit" ]]; then
      skip "GuardDuty delegated admin already set to $audit in $region"
    elif [[ -n "$cur_admin" ]]; then
      [[ "$GUARDDUTY_REPLACE_ADMIN" == "true" ]] \
        || die "GuardDuty in $region already has delegated admin $cur_admin. Only one is allowed. Set GUARDDUTY_REPLACE_ADMIN=true to replace it with $audit (check first that it has no members you rely on)."
      warn "replacing GuardDuty delegated admin $cur_admin with $audit in $region"
      aws guardduty disable-organization-admin-account --admin-account-id "$cur_admin" --region "$region"
      for _ in 1 2 3 4 5 6; do
        [[ -z "$(aws guardduty list-organization-admin-accounts --region "$region" --query 'AdminAccounts[0].AdminAccountId' --output text | first_value)" ]] && break
        sleep 5
      done
      aws guardduty enable-organization-admin-account --admin-account-id "$audit" --region "$region"
    else
      log "delegating GuardDuty admin to $audit in $region"
      aws guardduty enable-organization-admin-account --admin-account-id "$audit" --region "$region"
    fi
    ( assume_in "$audit"
      det="$(aws guardduty list-detectors --region "$region" --query 'DetectorIds[0]' --output text | first_value)"
      [[ -n "$det" ]] || det="$(aws guardduty create-detector --enable --region "$region" --query DetectorId --output text)"
      aws guardduty update-organization-configuration --detector-id "$det" --auto-enable-organization-members ALL --region "$region" )
  done

  if [[ "$ENABLE_SECURITY_HUB" == "true" ]]; then
    securityhub_setup "$audit"
  else
    skip "Security Hub (ENABLE_SECURITY_HUB=true to enable and delegate to Audit)"
  fi

  # IAM Access Analyzer (organization, external access = free) delegated to the Audit account.
  aws organizations enable-aws-service-access --service-principal access-analyzer.amazonaws.com 2>/dev/null || true
  aws organizations register-delegated-administrator --account-id "$audit" \
    --service-principal access-analyzer.amazonaws.com 2>/dev/null || skip "Access Analyzer delegation already set"

  if [[ -z "$targets" ]]; then
    warn "none of the target OUs ($TARGET_OU_NAMES) exist; skipping the account baseline StackSet"
  else
    cfn_deploy "$STACK_ACCOUNT_BASELINE" layer2-baseline/account-baseline-stackset.yaml --capabilities CAPABILITY_NAMED_IAM \
      --parameter-overrides TargetOuIds="$targets" StackSetRegions="$GOVERNED_REGIONS" SecurityAccountId="$audit"

    if [[ "$USE_GUARDDUTY_STACKSET" == "true" ]]; then
      cfn_deploy "$STACK_GUARDDUTY" layer2-baseline/guardduty-detector-stackset.yaml --parameter-overrides TargetOuIds="$targets"
    fi
  fi

  # Alerting lives IN the Audit account (event bus + SNS + Access Analyzer).
  # Access Analyzer: only one ORGANIZATION analyzer is allowed per Region and analyzer names are unique per
  # Region whatever their type. An organization analyzer made outside this stack is reused; a same-named
  # analyzer of another type (e.g. ACCOUNT) makes us pick a different name. One this stack owns stays managed.
  ( assume_in "$audit"
    aa=true; aa_name="org-external-access"
    [[ "$ENABLE_ACCESS_ANALYZER" == "true" ]] || { aa=false; skip "Access Analyzer (ENABLE_ACCESS_ANALYZER=true to deploy)"; }
    org_aa="$(aws accessanalyzer list-analyzers --type ORGANIZATION --query 'analyzers[0].name' --output text | first_value)"
    st="$(aws cloudformation describe-stack-resource --stack-name "$STACK_SECURITY_ACCOUNT" --logical-resource-id OrgAccessAnalyzer \
          --query 'StackResourceDetail.ResourceStatus' --output text 2>/dev/null || true)"
    case "$st" in CREATE_COMPLETE|UPDATE_COMPLETE) owned=true;; *) owned=false;; esac
    if [[ "$aa" == true && "$owned" != true ]]; then
      if [[ -n "$org_aa" ]]; then
        aa=false; skip "organization Access Analyzer '$org_aa' already exists (reused)"
      elif [[ -n "$(aws accessanalyzer list-analyzers --query "analyzers[?name=='$aa_name'].name | [0]" --output text | first_value)" ]]; then
        aa_name="org-external-access-ct"; warn "an analyzer named org-external-access already exists (not organization type); using $aa_name"
      fi
    fi
    cfn_deploy "$STACK_SECURITY_ACCOUNT" layer2-baseline/security-account.yaml --capabilities CAPABILITY_NAMED_IAM \
      --parameter-overrides ManagementAccountId="$MGMT_ID" NotificationEmail="${ALERT_EMAIL:-}" OrgId="$ORG_ID" \
        EnableAccessAnalyzer="$aa" AccessAnalyzerName="$aa_name" )

  # Critical-event forwarding: member accounts via StackSet, management account via a plain stack.
  # Governed regions plus the global-services region (global IAM / sign-in events only land there).
  ev_regions="$(csv_unique "$GOVERNED_REGIONS,$GLOBAL_SERVICES_REGION")"
  if [[ -n "$(alert_ou_ids "$ROOT_ID")" ]]; then
    stackset_ensure "$STACKSET_EVENT_ALERTS" layer2-baseline/event-alerts.yaml "$(alert_ou_ids "$ROOT_ID")" "$ev_regions" \
      ParameterKey=AuditAccountId,ParameterValue="$audit" ParameterKey=AuditBusRegion,ParameterValue="$HOME_REGION"
  else
    warn "none of the alert OUs ($ALERT_OU_NAMES) exist; skipping the member-account event-alert StackSet"
  fi
  for region in $(echo "$ev_regions" | tr ',' ' '); do
    AWS_DEFAULT_REGION="$region" cfn_deploy "$STACK_EVENT_ALERTS_MGMT" layer2-baseline/event-alerts.yaml --capabilities CAPABILITY_NAMED_IAM \
      --parameter-overrides AuditAccountId="$audit" AuditBusRegion="$HOME_REGION"
  done

  if [[ "$HARDEN_ACCOUNTS" == "true" ]]; then "$REPO_ROOT/scripts/harden-accounts.sh"; fi
}

case "$PHASE" in
  0) phase0 ;; 1) phase1 ;; 2) phase2 ;;
  all) phase0; phase1; phase2 ;;
  *) die "Usage: $0 [0|1|2|all]" ;;
esac
log "done"
