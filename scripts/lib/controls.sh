#!/usr/bin/env bash
# Control Tower control helpers (enable, update parameters, disable tagged).
# Sourced by scripts/lib/init.sh. Compatible with macOS bash 3.2.

# --- Control Tower controls ------------------------------------------------
# enable_control <control-id> <ou-arn> [parameters-json]; skips if already enabled.
enable_control() {
  local id="$1" ou="$2" params="${3:-}" arn="arn:aws:controlcatalog:::control/$1" op st
  local ec
  ec="$(aws controltower list-enabled-controls --target-identifier "$ou" \
        --query "enabledControls[?controlIdentifier=='$arn'].arn | [0]" --output text | first_value)"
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
    v="$(aws controltower list-tags-for-resource --resource-arn "$ec" --query "tags.\"$TAG_KEY\"" --output text 2>/dev/null | first_value)"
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

# ensure_ou_baseline <ou-arn>: register an OU with Control Tower (enable AWSControlTowerBaseline).
# Without it Control Tower refuses detective (AWS Config based) controls on the OU:
#   "The organizational unit does not have a successful config baseline enabled."
ensure_ou_baseline() {
  local ou="$1" base="arn:aws:controltower:$HOME_REGION::baseline/$OU_BASELINE_ID" cur idc op st
  cur="$(aws controltower list-enabled-baselines --query \
         "enabledBaselines[?targetIdentifier=='$ou' && baselineIdentifier=='$base'].statusSummary.status | [0]" --output text | first_value)"
  case "$cur" in
    SUCCEEDED) skip "OU $ou already registered with Control Tower"; return 0;;
    UNDER_CHANGE) log "OU $ou registration in progress, waiting"; wait_ou_baseline "$ou" "$base"; return $?;;
  esac
  # Identity Center baseline (present when the landing zone has access management enabled)
  idc="$(aws controltower list-enabled-baselines --query \
         "enabledBaselines[?contains(baselineIdentifier,'IdentityCenterBaseline') || ends_with(baselineIdentifier,'LN25R72TTG6IGPTQ')].arn | [0]" --output text | first_value)"
  log "registering OU $ou with Control Tower (baseline $OU_BASELINE_VERSION)"
  if [[ -n "$idc" ]]; then
    op="$(aws controltower enable-baseline --baseline-identifier "$base" --baseline-version "$OU_BASELINE_VERSION" \
          --target-identifier "$ou" --parameters "[{\"key\":\"IdentityCenterEnabledBaselineArn\",\"value\":\"$idc\"}]" \
          --tags "$TAG_KEY=$TAG_VALUE" --query operationIdentifier --output text)" || return 1
  else
    op="$(aws controltower enable-baseline --baseline-identifier "$base" --baseline-version "$OU_BASELINE_VERSION" \
          --target-identifier "$ou" --tags "$TAG_KEY=$TAG_VALUE" --query operationIdentifier --output text)" || return 1
  fi
  while :; do
    st="$(aws controltower get-baseline-operation --operation-identifier "$op" --query 'baselineOperation.status' --output text)"
    case "$st" in SUCCEEDED) return 0;; FAILED) warn "OU baseline failed: $(aws controltower get-baseline-operation --operation-identifier "$op" --query 'baselineOperation.statusMessage' --output text)"; return 1;; esac
    sleep 15
  done
}

wait_ou_baseline() {  # wait_ou_baseline <ou-arn> <baseline-arn>
  local st
  while :; do
    st="$(aws controltower list-enabled-baselines --query \
          "enabledBaselines[?targetIdentifier=='$1' && baselineIdentifier=='$2'].statusSummary.status | [0]" --output text)"
    case "$st" in SUCCEEDED) return 0;; FAILED) return 1;; esac; sleep 15
  done
}
