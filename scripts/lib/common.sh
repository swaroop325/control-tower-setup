#!/usr/bin/env bash
# Settings loading and logging. Sourced by scripts/lib/init.sh.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TAG_KEY=ManagedBy
TAG_VALUE=control-tower-setup

# config.env: only set variables that are not already in the environment, so a
# value given on the command line always wins.
if [[ -f "$REPO_ROOT/config.env" ]]; then
  while IFS= read -r _line || [[ -n "$_line" ]]; do
    [[ "$_line" =~ ^[[:space:]]*# || -z "${_line//[[:space:]]/}" ]] && continue
    _k="${_line%%=*}"; _v="${_line#*=}"
    _v="${_v%%[[:space:]]#*}"                       # drop an inline "  # comment"
    _v="${_v%"${_v##*[![:space:]]}"}"               # trim trailing whitespace
    _v="${_v%\"}"; _v="${_v#\"}"
    [[ -n "${!_k+x}" ]] || export "$_k=$_v"
  done < "$REPO_ROOT/config.env"
  unset _line _k _v
fi

HOME_REGION="${HOME_REGION:-$(aws configure get region 2>/dev/null || true)}"
: "${HOME_REGION:?Set HOME_REGION (or configure a default AWS region)}"
export AWS_DEFAULT_REGION="$HOME_REGION" AWS_PAGER=""
: "${GOVERNED_REGIONS:=$HOME_REGION}"

set -a
# shellcheck source=../../config/defaults.env
. "$REPO_ROOT/config/defaults.env"
set +a
: "${ALLOWED_REGIONS:=$GOVERNED_REGIONS,$GLOBAL_SERVICES_REGION}"

log()  { printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
skip() { printf '\033[1;33m[skip]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;31m[warn]\033[0m %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }
need() { local v; for v in "$@"; do [[ -n "${!v:-}" ]] || die "Missing required setting: $v (export it or put it in config.env)"; done; }

# csv_unique "a,b,a" -> "a,b"          csv_to_json_list "a,b" -> ["a","b"]
csv_unique()       { echo "$1" | tr ',' '\n' | sed '/^$/d' | sort -u | paste -sd, -; }
csv_to_json_list() { echo "$1" | tr ',' '\n' | sed '/^$/d' | sort -u | awk 'BEGIN{printf "["} {printf "%s\"%s\"", (NR>1?",":""), $0} END{printf "]"}'; }

# first_value: first non-empty, non-"None" line of stdin ("" if none).
# Why: the AWS CLI applies --query to each result PAGE separately, so a "... | [0]" query on a
# paginated list returns one line per page (e.g. "None", "<value>", "None"). Always pipe such
# results through this instead of trusting a single value.
first_value() { local v; v="$(grep -v -e '^None$' -e '^$' | head -n1)" || true; printf '%s' "$v"; }
