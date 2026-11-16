#!/usr/bin/env bash
# Layer 3 - create an OU and/or a new AWS account that is enrolled in Control Tower and carries every
# baseline and best practice of this repo. Standalone: it detects the existing setup itself.
#
#   scripts/new-account.sh --ou Finance --name finance-prod --email aws-finance-prod@example.com \
#       --sso-email jane@example.com --sso-first Jane --sso-last Doe --env prod --owner jane --apply
#
# Without --apply nothing is changed: it prints what it detected and what it would do (plan mode).
# Detects: landing zone (ACTIVE, drift, governed Regions, Audit/Log Archive accounts), the OU and whether it is
# registered with Control Tower, an existing account by name/email, Account Factory availability, GuardDuty and
# Security Hub administration. Applies: OU creation under a policy-bearing parent, OU registration, Account Factory
# enrollment, tags, hardening, GuardDuty/Security Hub membership, StackSet rollout checks, optional account budget.
set -euo pipefail
. "$(dirname "$0")/lib/init.sh"

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; cat <<'U'

Options:
  --ou NAME            OU for the account (created under --parent if it does not exist)
  --parent NAME        parent for a new OU (default: NEW_ACCOUNT_PARENT_OU = Workloads)
  --no-create-ou       strict: the OU must already exist (account in an existing OU)
  --new-ou             strict: the OU must NOT exist yet (create from scratch)
  --engine cli|stack   cli: the script calls the APIs (default); stack: one CloudFormation stack per account
  --name NAME          account name            --email EMAIL   account root email (never used before)
  --sso-email/--sso-first/--sso-last   the Identity Center user Account Factory creates for the account
  --env/--owner/--cost-center/--project/--data-class VALUE   tags (or --tag Key=Value, repeatable)
  --budget USD         create a monthly budget in the new account (alerts go to ALERT_EMAIL)
  --no-harden          skip scripts/harden-accounts.sh
  --apply              make the changes (default is plan only)         -h, --help
With only --ou (no --name/--email) it creates and registers the OU and stops.
U
}

NAME=""; EMAIL=""; OU=""; PARENT="$NEW_ACCOUNT_PARENT_OU"
SSO_EMAIL="$NEW_ACCOUNT_SSO_EMAIL"; SSO_FIRST="$NEW_ACCOUNT_SSO_FIRST"; SSO_LAST="$NEW_ACCOUNT_SSO_LAST"
BUDGET="$NEW_ACCOUNT_BUDGET_USD"; HARDEN=true; TAGS=(); OU_RULE="auto"; ENGINE="$NEW_ACCOUNT_ENGINE"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ou) OU="${2:?}"; shift 2;;            --parent) PARENT="${2:?}"; shift 2;;
    --name) NAME="${2:?}"; shift 2;;        --email) EMAIL="${2:?}"; shift 2;;
    --sso-email) SSO_EMAIL="${2:?}"; shift 2;;  --sso-first) SSO_FIRST="${2:?}"; shift 2;;  --sso-last) SSO_LAST="${2:?}"; shift 2;;
    --env) TAGS+=("Environment=${2:?}"); shift 2;;       --owner) TAGS+=("Owner=${2:?}"); shift 2;;
    --cost-center) TAGS+=("CostCenter=${2:?}"); shift 2;; --project) TAGS+=("Project=${2:?}"); shift 2;;
    --data-class) TAGS+=("DataClassification=${2:?}"); shift 2;; --tag) TAGS+=("${2:?}"); shift 2;;
    --no-create-ou) OU_RULE="existing"; shift;;  --new-ou) OU_RULE="new"; shift;;  --engine) ENGINE="${2:?}"; shift 2;;
    --budget) BUDGET="${2:?}"; shift 2;;    --no-harden) HARDEN=false; shift;;
    --apply) APPLY=true; shift;;            --plan) APPLY=false; shift;;
    -h|--help) usage; exit 0;;              *) die "Unknown option: $1 (see --help)";;
  esac
done
[[ -n "$OU" ]] || { usage; die "--ou is required"; }
if [[ -n "$NAME$EMAIL" ]]; then
  [[ -n "$NAME" && -n "$EMAIL" ]] || die "--name and --email go together"
  [[ ${#NAME} -le 50 ]] || die "account name must be 50 characters or fewer"
  [[ "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "invalid email: $EMAIL"
fi
case "$ENGINE" in cli|stack) ;; *) die "--engine must be cli or stack";; esac
case "$OU" in "$SECURITY_OU_NAME") die "'$OU' is the Control Tower core OU; choose another.";; esac

aws sts get-caller-identity --query Arn --output text >/dev/null || die "AWS credentials not working"
MGMT_ID="$(aws sts get-caller-identity --query Account --output text)"
org_present || die "This account is not in an AWS Organization."
ROOT_ID="$(root_id)"; ORG_ID="$(aws organizations describe-organization --query Organization.Id --output text)"
[[ "$(aws organizations describe-organization --query Organization.MasterAccountId --output text)" == "$MGMT_ID" ]] \
  || die "Run this from the organization's management account"

# ---- detect the existing setup ---------------------------------------------------------------
detect_landing_zone
detect_account_factory
[[ "$(csv_unique "$LZ_REGIONS")" == "$(csv_unique "$GOVERNED_REGIONS")" ]] || warn "config GOVERNED_REGIONS ($GOVERNED_REGIONS) differs from the landing zone ($LZ_REGIONS); using the landing zone's"
export GOVERNED_REGIONS="$LZ_REGIONS"

# find an OU by name: under the requested parent first, then the root, then one level below root OUs
find_ou() {
  local name="$1" id child
  for p in "$2" "$ROOT_ID"; do [[ -n "$p" ]] || continue; id="$(ou_id "$name" "$p")"; [[ -z "$id" ]] || { echo "$id"; return; }; done
  for child in $(aws organizations list-organizational-units-for-parent --parent-id "$ROOT_ID" --query 'OrganizationalUnits[].Id' --output text); do
    id="$(ou_id "$name" "$child")"; [[ -z "$id" ]] || { echo "$id"; return; }
  done
}
if [[ "$PARENT" == "root" ]]; then PARENT_ID="$ROOT_ID"; else PARENT_ID="$(ou_id "$PARENT" "$ROOT_ID")"; fi
OU_ID="$(find_ou "$OU" "$PARENT_ID")"
OU_STATE="missing"; OU_REG=""
if [[ -n "$OU_ID" ]]; then OU_STATE="exists ($OU_ID)"; OU_REG="$(ou_baseline_status "$OU_ID")"; fi

case "$OU_RULE" in
  existing) [[ -n "$OU_ID" ]] || die "--no-create-ou: OU '$OU' does not exist. Create it first, or drop the flag to let this script create it.";;
  new)      [[ -z "$OU_ID" ]] || die "--new-ou: OU '$OU' already exists ($OU_ID). Drop the flag to use it.";;
esac
if [[ -z "$NAME" ]]; then MODE="C  OU only (create + register, no account)"
elif [[ -n "$OU_ID" ]]; then MODE="A  new account in an existing OU"
else MODE="B  from scratch: new OU + new account"; fi

ACCT_ID=""; ACCT_NOTE=""
if [[ -n "$EMAIL" ]]; then
  ACCT_ID="$(aws organizations list-accounts --query "Accounts[?Email=='$EMAIL' || Name=='$NAME'] | [?Status=='ACTIVE'].Id | [0]" --output text | first_value)"
  if [[ -n "$ACCT_ID" ]]; then
    PP="$(aws servicecatalog scan-provisioned-products --access-level-filter Key=Account,Value=self \
          --query "ProvisionedProducts[?Name=='$NAME'].Status | [0]" --output text | first_value)"
    ACCT_NOTE="exists ($ACCT_ID), $([[ "$PP" == "AVAILABLE" ]] && echo "enrolled via Account Factory" || echo "NOT provisioned through Account Factory")"
  else ACCT_NOTE="will be created"; fi
fi

case "$ACCT_ID" in
  "$MGMT_ID"|"$AUDIT_ID"|"$LOGARCHIVE_ID") [[ -z "$ACCT_ID" ]] || die "Account $ACCT_ID is a core account (management / Audit / Log Archive); this script only adds workload accounts.";;
esac

echo
echo "================ detected setup ================"
printf '  %-24s %s\n' "management account" "$MGMT_ID ($ORG_ID)" \
  "landing zone" "$LZ_STATUS, drift $LZ_DRIFT, version $LZ_VERSION" \
  "governed Regions" "$LZ_REGIONS" "Audit / Log Archive" "$AUDIT_ID / $LOGARCHIVE_ID" \
  "Account Factory" "$AF_PRODUCT (artifact $AF_ARTIFACT)" \
  "OU '$OU'" "$OU_STATE, $([[ -n "$OU_REG" ]] && echo "Control Tower baseline $OU_REG" || echo "not registered")" \
  "OU parent" "${PARENT} ($PARENT_ID)" "mode" "$MODE" "engine" "$ENGINE"
[[ -z "$NAME" ]] || printf '  %-24s %s\n' "account '$NAME'" "$ACCT_NOTE" "root email" "$EMAIL"
echo "================================================"; echo
[[ "$APPLY" == "true" ]] && log "APPLY mode: changes will be made" || log "PLAN mode: nothing will be changed (add --apply)"

# ---- checks that decide whether the plan is safe ---------------------------------------------
if [[ -z "$OU_ID" ]]; then
  [[ -n "$PARENT_ID" ]] || die "Parent OU '$PARENT' not found."
  if [[ "$PARENT_ID" == r-* ]] || ! ou_in_target_tree "$PARENT_ID"; then
    die "A new OU would sit outside the policy tree (TARGET_OU_NAMES=$TARGET_OU_NAMES), so it would not inherit the SCPs, controls and baselines. Use --parent with one of those OUs, or add the name to TARGET_OU_NAMES and run scripts/deploy.sh 1 first."
  fi
elif ! ou_in_target_tree "$OU_ID"; then
  warn "OU '$OU' is not in the policy tree (TARGET_OU_NAMES=$TARGET_OU_NAMES): it will not inherit this repo's SCPs/controls."
fi
if [[ -n "$NAME" ]]; then
  for t in $(echo "$ACCOUNT_REQUIRED_TAGS" | tr ',' ' '); do
    printf '%s\n' ${TAGS[@]+"${TAGS[@]}"} | grep -q "^$t=" || warn "tag '$t' not provided (tag policy expects: $ACCOUNT_REQUIRED_TAGS)"
  done
  if [[ -z "$ACCT_ID" ]]; then
    [[ -n "$SSO_EMAIL" && -n "$SSO_FIRST" && -n "$SSO_LAST" ]] \
      || { [[ "$APPLY" == "true" ]] && die "Account Factory needs an Identity Center user: --sso-email, --sso-first, --sso-last (or NEW_ACCOUNT_SSO_* in config.env)"; \
           warn "missing --sso-email/--sso-first/--sso-last: required to create the account"; }
  fi
fi

# ---- engine "stack": one CloudFormation stack per account (layer3-accounts/account.yaml) -----
# Two deployments of the SAME stack: (1) OU + registration, then wait until Account Factory offers the OU
# (a single deployment would race that refresh), (2) the account. Re-runs keep the choices the stack was made with.
run_stack_engine() {
  local stack safe create_ou="" register="" ex_ou="" parent="" idc="" a_ou_id tags_env="" tags_owner="" tags_cc="" tags_proj="" tags_dc="" t
  safe="$(printf '%s' "${NAME:-$OU}" | tr -c 'A-Za-z0-9' '-' | sed 's/-*$//')"
  stack="${STACK_ACCOUNT_PREFIX}-${safe}"
  for t in ${TAGS[@]+"${TAGS[@]}"}; do
    case "$t" in Environment=*) tags_env="${t#*=}";; Owner=*) tags_owner="${t#*=}";; CostCenter=*) tags_cc="${t#*=}";;
                 Project=*) tags_proj="${t#*=}";; DataClassification=*) tags_dc="${t#*=}";; esac
  done
  if stack_exists "$stack"; then
    create_ou="$(stack_param "$stack" CreateOu)"; register="$(stack_param "$stack" RegisterOu)"
    ex_ou="$(stack_param "$stack" ExistingOuId)"; parent="$(stack_param "$stack" ParentOuId)"
    skip "stack $stack exists; keeping its OU settings (create=$create_ou register=$register)"
  elif [[ -z "$OU_ID" ]]; then create_ou=true; parent="$PARENT_ID"; register=true
  else create_ou=false; ex_ou="$OU_ID"; [[ "$OU_REG" == "SUCCEEDED" ]] && register=false || register=true; fi
  idc="$(aws controltower list-enabled-baselines --query "enabledBaselines[?ends_with(baselineIdentifier,'$IDC_BASELINE_ID')].arn | [0]" --output text | first_value)"

  common=(OrganizationId="$ORG_ID" OuName="$OU" CreateOu="$create_ou" ParentOuId="$parent" ExistingOuId="$ex_ou"
          RegisterOu="$register" BaselineId="$OU_BASELINE_ID" BaselineVersion="$OU_BASELINE_VERSION"
          IdentityCenterBaselineArn="$idc" ProductId="$AF_PRODUCT" ProvisioningArtifactId="$AF_ARTIFACT" PathId="$AF_PATH"
          Environment="$tags_env" Owner="$tags_owner" CostCenter="$tags_cc" Project="$tags_proj" DataClassification="$tags_dc")
  acct=(AccountName="$NAME" AccountEmail="$EMAIL" SsoUserEmail="$SSO_EMAIL" SsoUserFirstName="$SSO_FIRST" SsoUserLastName="$SSO_LAST")

  if [[ "$APPLY" != "true" ]]; then
    printf '\033[1;36m[plan]\033[0m stack %s, step 1: %s OU %s, %s\n' "$stack" "$([[ "$create_ou" == true ]] && echo "create" || echo "use existing")" "$OU" \
      "$([[ "$register" == true ]] && echo "register it with Control Tower" || echo "already registered")"
    [[ -z "$NAME" ]] || { printf '\033[1;36m[plan]\033[0m wait until Account Factory offers the OU\n'
                         printf '\033[1;36m[plan]\033[0m stack %s, step 2: provision account %s (10-30 min)\n' "$stack" "$NAME"; }
    OU_ID="${OU_ID:-<new-ou>}"; ACCT_ID="${ACCT_ID:-<new-account>}"; return 0
  fi
  # step 1: OU + registration (no account yet)
  if [[ "$create_ou" == "true" || "$register" == "true" ]]; then
    cfn_deploy "$stack" layer3-accounts/account.yaml --capabilities CAPABILITY_IAM --parameter-overrides "${common[@]}" CreateAccount=false
  fi
  OU_ID="$(stack_output "$stack" OuId 2>/dev/null || true)"; [[ -n "$OU_ID" && "$OU_ID" != "None" ]] || OU_ID="$ex_ou"
  [[ -n "$NAME" ]] || { log "OU only: done."; exit 0; }
  [[ -z "$ACCT_ID" ]] || { skip "account $NAME already exists ($ACCT_ID)"; return 0; }
  # step 2: wait for Account Factory, then add the account to the same stack
  log "waiting for Account Factory to offer '$OU ($OU_ID)'"
  for _ in $(seq 1 40); do account_factory_lists_ou "$OU ($OU_ID)" && break; sleep 15; done
  account_factory_lists_ou "$OU ($OU_ID)" || die "Account Factory does not list the OU yet; re-run in a few minutes (the stack keeps its progress)."
  cfn_deploy "$stack" layer3-accounts/account.yaml --capabilities CAPABILITY_IAM --parameter-overrides "${common[@]}" "${acct[@]}" CreateAccount=true
  ACCT_ID="$(account_id_by_name "$NAME")"; log "created account $ACCT_ID"
}

if [[ "$ENGINE" == "stack" ]]; then
  run_stack_engine
else
  # ---- 1. OU ------------------------------------------------------------------------------------
  if [[ -z "$OU_ID" ]]; then
    if [[ "$APPLY" == "true" ]]; then
      log "creating OU '$OU' under '$PARENT'"
      OU_ID="$(aws organizations create-organizational-unit --parent-id "$PARENT_ID" --name "$OU" \
               --tags "Key=$TAG_KEY,Value=$TAG_VALUE" --query 'OrganizationalUnit.Id' --output text)"
    else printf '\033[1;36m[plan]\033[0m create OU %s under %s\n' "$OU" "$PARENT"; OU_ID="<new-ou>"; fi
  fi
  if [[ "$OU_REG" != "SUCCEEDED" ]]; then
    if [[ "$APPLY" == "true" ]]; then ensure_ou_baseline "arn:aws:organizations::$MGMT_ID:ou/$ORG_ID/$OU_ID" || die "OU registration failed"
    else printf '\033[1;36m[plan]\033[0m register OU %s with Control Tower (baseline %s); it inherits controls and policies from its parent\n' "$OU" "$OU_BASELINE_VERSION"; fi
  else skip "OU '$OU' is already registered with Control Tower"; fi

  [[ -n "$NAME" ]] || { log "OU only: done. Re-run with --name/--email to add an account."; exit 0; }

  # ---- 2. account -------------------------------------------------------------------------------
  if [[ -z "$ACCT_ID" ]]; then
    if [[ "$APPLY" == "true" ]]; then
      log "waiting for Account Factory to offer '$OU ($OU_ID)'"
      for _ in $(seq 1 40); do account_factory_lists_ou "$OU ($OU_ID)" && break; sleep 15; done
      account_factory_lists_ou "$OU ($OU_ID)" || die "Account Factory does not list the OU yet; retry in a few minutes."
      provision_account "$NAME" "$EMAIL" "$SSO_EMAIL" "$SSO_FIRST" "$SSO_LAST" "$OU ($OU_ID)" || die "account creation failed"
      ACCT_ID="$NEW_ACCOUNT_ID"; log "created account $ACCT_ID"
    else printf '\033[1;36m[plan]\033[0m provision account %s (%s) in %s through Account Factory (10-30 min)\n' "$NAME" "$EMAIL" "$OU"; ACCT_ID="<new-account>"; fi
  else
    skip "account $NAME already exists ($ACCT_ID)"
    case "$ACCT_NOTE" in *NOT\ provisioned*) warn "account is not enrolled through Account Factory; enrol it in the console (Control Tower > Organization > Enroll) before relying on the baseline.";; esac
  fi

fi

# ---- 3. tags, hardening, security services, rollout checks ------------------------------------
tagargs=("Key=$TAG_KEY,Value=$TAG_VALUE")
for t in ${TAGS[@]+"${TAGS[@]}"}; do tagargs+=("Key=${t%%=*},Value=${t#*=}"); done
do_or_plan "tagging account $ACCT_ID: ${tagargs[*]}" aws organizations tag-resource --resource-id "$ACCT_ID" --tags "${tagargs[@]}"

if [[ "$HARDEN" == "true" ]]; then
  do_or_plan "hardening $ACCT_ID (password policy, S3 public-access block, EBS default encryption in: $GOVERNED_REGIONS)" "$REPO_ROOT/scripts/harden-accounts.sh" "$ACCT_ID"
fi
if [[ "$APPLY" == "true" ]]; then
  ensure_guardduty_member "$ACCT_ID" "$EMAIL"
  ensure_securityhub_member "$ACCT_ID" "$EMAIL"
  if ou_in_target_tree "$OU_ID" || case ",$ALERT_OU_NAMES," in *",$OU,"*) true;; *) false;; esac; then
    log "waiting for the event-alert StackSet to reach $ACCT_ID (up to 15 min)"
    wait_stackset_account "$STACKSET_EVENT_ALERTS" "$ACCT_ID" "$HOME_REGION" 15 && log "event alerts deployed" \
      || warn "event-alert StackSet has not reached $ACCT_ID yet; it deploys automatically and can lag"
  fi
  [[ "$BUDGET" -gt 0 ]] 2>/dev/null && create_account_budget "$ACCT_ID" "$BUDGET" "${ALERT_EMAIL:?ALERT_EMAIL is needed for the account budget}" || true
else
  printf '\033[1;36m[plan]\033[0m verify GuardDuty / Security Hub membership in the Audit account for %s\n' "$ACCT_ID"
  printf '\033[1;36m[plan]\033[0m wait for the %s and %s StackSets to reach the account\n' "$STACKSET_EVENT_ALERTS" "$STACK_ACCOUNT_BASELINE"
  [[ "$BUDGET" -gt 0 ]] 2>/dev/null && printf '\033[1;36m[plan]\033[0m create a %s USD/month budget in the account\n' "$BUDGET"
fi

echo
log "$([[ "$APPLY" == "true" ]] && echo "done" || echo "plan complete - re-run with --apply to make these changes")"
[[ "$APPLY" == "true" ]] && cat <<EOF
Next steps for $NAME ($ACCT_ID):
  - sign in through the Identity Center portal (the SSO user '$SSO_EMAIL' was created by Account Factory)
  - enable MFA on the account's root user and store the credentials in your vault
  - confirm the SNS/budget subscription emails if you set a budget
