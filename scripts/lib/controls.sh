#!/usr/bin/env bash
# Control Tower control helpers (enable, update parameters, disable tagged).
# Sourced by scripts/lib/init.sh. Compatible with macOS bash 3.2.

# --- Control Tower controls ------------------------------------------------
# enable_control <control-id> <ou-arn> [parameters-json]; skips if already enabled.
enable_control() {
  local id="$1" ou="$2" params="${3:-}" arn="arn:aws:controlcatalog:::control/$1" op st
  local ec
  ec="$(aws controltower list-enabled-controls --target-identifier "$ou" \
        --query "enabledControls[?controlIdentifier=='$arn'].arn | [0]" --output text | sed 's/^None$//')"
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
    v="$(aws controltower list-tags-for-resource --resource-arn "$ec" --query "tags.\"$TAG_KEY\"" --output text 2>/dev/null | sed 's/^None$//')"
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
