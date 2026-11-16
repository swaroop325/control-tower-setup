#!/usr/bin/env bash
# Helpers for scripts/new-account.sh: detect the existing Control Tower setup, create and register an
# OU, provision an account through Account Factory, and verify the baseline reached it.
# Sourced by scripts/lib/init.sh. Compatible with macOS bash 3.2.

APPLY=false
# do_or_plan <description> <command...>: run the command with --apply, otherwise print it.
do_or_plan() {
  local what="$1"; shift
  if [[ "$APPLY" == "true" ]]; then log "$what"; "$@"; else printf '\033[1;36m[plan]\033[0m %s\n' "$what"; fi
}

# ---- detection --------------------------------------------------------------------------------
# detect_landing_zone: fills LZ_ARN, LZ_STATUS, LZ_DRIFT, LZ_VERSION, LZ_REGIONS, AUDIT_ID, LOGARCHIVE_ID.
detect_landing_zone() {
  LZ_ARN="$(lz_arn)"
  [[ -n "$LZ_ARN" ]] || die "No Control Tower landing zone found in $HOME_REGION. Run scripts/deploy.sh 0 first."
  local j
  j="$(aws controltower get-landing-zone --landing-zone-identifier "$LZ_ARN" --output json)"
  LZ_STATUS="$(echo "$j" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["landingZone"]["status"])')"
  LZ_DRIFT="$(echo "$j" | python3 -I -c 'import sys,json;d=json.load(sys.stdin)["landingZone"];print((d.get("driftStatus") or {}).get("status","-"))')"
  LZ_VERSION="$(echo "$j" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["landingZone"].get("version","-"))')"
  LZ_REGIONS="$(echo "$j" | python3 -I -c 'import sys,json;print(",".join(json.load(sys.stdin)["landingZone"]["manifest"].get("governedRegions",[])))')"
  AUDIT_ID="$(echo "$j" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["landingZone"]["manifest"].get("securityRoles",{}).get("accountId",""))')"
  LOGARCHIVE_ID="$(echo "$j" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["landingZone"]["manifest"].get("centralizedLogging",{}).get("accountId",""))')"
  [[ "$LZ_STATUS" == "ACTIVE" ]] || die "Landing zone is $LZ_STATUS, not ACTIVE. Wait for it to finish (or fix it) first."
  [[ "$LZ_DRIFT" == "IN_SYNC" || "$LZ_DRIFT" == "-" ]] || warn "Landing zone drift status is $LZ_DRIFT; consider resolving it before adding accounts."
}

# ou_in_target_tree <ou-id>: is this OU, or one of its ancestors, listed in TARGET_OU_NAMES?
ou_in_target_tree() {
  local id="$1" name parent
  while [[ "$id" == ou-* ]]; do
    name="$(aws organizations describe-organizational-unit --organizational-unit-id "$id" --query 'OrganizationalUnit.Name' --output text)"
    case ",$TARGET_OU_NAMES," in *",$name,"*) return 0;; esac
    parent="$(aws organizations list-parents --child-id "$id" --query 'Parents[0].Id' --output text | first_value)"
    id="$parent"
  done
  return 1
}

# ou_baseline_status <ou-id> -> SUCCEEDED | UNDER_CHANGE | FAILED | "" (not registered)
ou_baseline_status() {
  local arn="arn:aws:organizations::$MGMT_ID:ou/$ORG_ID/$1"
  aws controltower list-enabled-baselines --output json | python3 -I -c '
import sys,json
t=sys.argv[1]; b=sys.argv[2]
for e in json.load(sys.stdin)["enabledBaselines"]:
    if e["targetIdentifier"]==t and e["baselineIdentifier"].endswith("/"+b):
        print(e.get("statusSummary",{}).get("status","")); break
' "$arn" "$OU_BASELINE_ID"
}

# Account Factory product details (product id, newest artifact, launch path) -> AF_PRODUCT, AF_ARTIFACT, AF_PATH
detect_account_factory() {
  AF_PRODUCT="$(aws servicecatalog search-products --filters "FullTextSearch=$ACCOUNT_FACTORY_PRODUCT_NAME" \
                --query "ProductViewSummaries[?Name=='$ACCOUNT_FACTORY_PRODUCT_NAME'].ProductId | [0]" --output text | first_value)"
  [[ -n "$AF_PRODUCT" ]] || die "Account Factory product '$ACCOUNT_FACTORY_PRODUCT_NAME' is not visible to this IAM identity. Associate it with the Account Factory portfolio in Service Catalog."
  AF_ARTIFACT="$(aws servicecatalog describe-product --id "$AF_PRODUCT" \
                 --query 'sort_by(ProvisioningArtifacts,&CreatedTime)[-1].Id' --output text)"
  AF_PATH="$(aws servicecatalog list-launch-paths --product-id "$AF_PRODUCT" --query 'LaunchPathSummaries[0].Id' --output text | first_value)"
  [[ -n "$AF_ARTIFACT" && -n "$AF_PATH" ]] || die "Could not resolve the Account Factory version or launch path."
}

# account_factory_lists_ou <"Name (ou-id)">: does Account Factory currently offer this OU?
account_factory_lists_ou() {
  aws servicecatalog describe-provisioning-parameters --product-id "$AF_PRODUCT" \
    --provisioning-artifact-id "$AF_ARTIFACT" --path-id "$AF_PATH" --output json | python3 -I -c '
import sys,json
want=sys.argv[1]
for p in json.load(sys.stdin)["ProvisioningArtifactParameters"]:
    if p["ParameterKey"]=="ManagedOrganizationalUnit":
        sys.exit(0 if want in ((p.get("ParameterConstraints") or {}).get("AllowedValues") or []) else 1)
sys.exit(1)' "$1"
}

# ---- actions ----------------------------------------------------------------------------------
# provision_account <name> <email> <sso-email> <sso-first> <sso-last> <"OU (id)"> -> sets NEW_ACCOUNT_ID
provision_account() {
  local name="$1" email="$2" sso="$3" first="$4" last="$5" ou="$6" rec st i out=""
  rec="$(aws servicecatalog provision-product --product-id "$AF_PRODUCT" --provisioning-artifact-id "$AF_ARTIFACT" \
        --path-id "$AF_PATH" --provisioned-product-name "$name" --provision-token "$(uuidgen)" \
        --provisioning-parameters "Key=AccountName,Value=$name" "Key=AccountEmail,Value=$email" \
          "Key=SSOUserEmail,Value=$sso" "Key=SSOUserFirstName,Value=$first" "Key=SSOUserLastName,Value=$last" \
          "Key=ManagedOrganizationalUnit,Value=$ou" \
        --tags "Key=$TAG_KEY,Value=$TAG_VALUE" --query 'RecordDetail.RecordId' --output text)" || return 1
  log "Account Factory record $rec; this usually takes 10-30 minutes"
  for ((i=0; i<ACCOUNT_PROVISION_TIMEOUT_MIN*2; i++)); do
    st="$(aws servicecatalog describe-record --id "$rec" --query 'RecordDetail.Status' --output text)"
    case "$st" in
      SUCCEEDED)
        NEW_ACCOUNT_ID="$(aws servicecatalog describe-record --id "$rec" --query "RecordOutputs[?OutputKey=='AccountId'].OutputValue | [0]" --output text | first_value)"
        [[ -n "$NEW_ACCOUNT_ID" ]] || NEW_ACCOUNT_ID="$(account_id_by_name "$name")"
        return 0;;
      FAILED)
        warn "Account Factory failed: $(aws servicecatalog describe-record --id "$rec" --query 'RecordDetail.RecordErrors[].Description' --output text)"
        return 1;;
    esac
    sleep 30
  done
  warn "timed out after ${ACCOUNT_PROVISION_TIMEOUT_MIN} minutes waiting for record $rec (it may still finish; re-run to continue)"; return 1
}

# stackset_has_account <stackset> <account-id> <region>: has the StackSet rolled out to this account?
stackset_has_account() {
  aws cloudformation list-stack-instances --stack-set-name "$1" --stack-instance-account "$2" --stack-instance-region "$3" \
    --query 'length(Summaries)' --output text 2>/dev/null | grep -qx '[1-9][0-9]*'
}

# wait_stackset_account <stackset> <account-id> <region> [minutes]
wait_stackset_account() {
  local i max=$(( ${4:-15} * 2 ))
  for ((i=0; i<max; i++)); do stackset_has_account "$1" "$2" "$3" && return 0; sleep 30; done
  return 1
}

# member_guardduty <account-id> <email>: associated as a GuardDuty member in the Audit account?
ensure_guardduty_member() {
  local acct="$1" email="$2" region det st
  for region in $(echo "$GOVERNED_REGIONS" | tr ',' ' '); do
    [[ "$(aws guardduty list-organization-admin-accounts --region "$region" --query 'AdminAccounts[0].AdminAccountId' --output text | first_value)" == "$AUDIT_ID" ]] \
      || { skip "GuardDuty admin in $region is not Audit; membership left to that admin"; continue; }
    ( assume_in "$AUDIT_ID"
      det="$(aws guardduty list-detectors --region "$region" --query 'DetectorIds[0]' --output text | first_value)"
      st="$(aws guardduty get-member --region "$region" --detector-id "$det" --account-ids "$acct" --query 'Members[0].RelationshipStatus' --output text 2>/dev/null | first_value)"
      if [[ "$st" == "Enabled" ]]; then skip "GuardDuty member $acct enabled in $region"
      else
        aws guardduty create-members --region "$region" --detector-id "$det" --account-details "AccountId=$acct,Email=$email" >/dev/null 2>&1 \
          && log "GuardDuty: associated $acct in $region (status: ${st:-new})" || warn "GuardDuty: could not associate $acct in $region yet (auto-enable will pick it up)"
      fi )
  done
}

ensure_securityhub_member() {
  local acct="$1" email="$2" region
  for region in $(echo "$GOVERNED_REGIONS" | tr ',' ' '); do
    [[ "$(securityhub_admin "$region")" == "$AUDIT_ID" ]] || { skip "Security Hub admin in $region is not Audit; skipping membership"; continue; }
    ( assume_in "$AUDIT_ID"
      aws securityhub create-members --region "$region" --account-details "AccountId=$acct,Email=$email" >/dev/null 2>&1 \
        && log "Security Hub: associated $acct in $region" || skip "Security Hub member $acct in $region (already associated)" )
  done
}

# create_account_budget <account-id> <usd> <alert-email>
create_account_budget() {
  local acct="$1" usd="$2" mail="$3" f
  f="$(mktemp)"; python3 -I - "$usd" "$mail" > "$f" <<'PY'
import sys,json
usd,mail=sys.argv[1],sys.argv[2]
def n(t,typ="ACTUAL"): return {"Notification":{"NotificationType":typ,"ComparisonOperator":"GREATER_THAN","Threshold":t,"ThresholdType":"PERCENTAGE"},
                              "Subscribers":[{"SubscriptionType":"EMAIL","Address":mail}]}
print(json.dumps({"Budget":{"BudgetName":"account-monthly-cost","BudgetType":"COST","TimeUnit":"MONTHLY",
  "BudgetLimit":{"Amount":usd,"Unit":"USD"}},"Notifications":[n(50),n(80),n(100),n(100,"FORECASTED")]}))
PY
  ( assume_in "$acct"
    if aws budgets describe-budget --account-id "$acct" --budget-name account-monthly-cost >/dev/null 2>&1; then skip "account budget already exists"
    else
      python3 -I -c '
import sys,json
d=json.load(open(sys.argv[1]))
open(sys.argv[2],"w").write(json.dumps(d["Budget"])); open(sys.argv[3],"w").write(json.dumps([dict(Notification=x["Notification"],Subscribers=x["Subscribers"]) for x in d["Notifications"]]))' "$f" "$f.b" "$f.n"
      aws budgets create-budget --account-id "$acct" --budget "file://$f.b" --notifications-with-subscribers "file://$f.n" \
        && log "created account budget ${usd} USD/month for $acct"
    fi )
  rm -f "$f" "$f.b" "$f.n"
}
