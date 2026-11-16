#!/usr/bin/env bash
# Single entry point: `. "$(dirname "$0")/lib/init.sh"` from any script.
_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for _f in common cfn org controls stacksets securityhub accounts; do
  # shellcheck disable=SC1090
  . "$_lib/$_f.sh"
done
unset _lib _f
