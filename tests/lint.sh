#!/usr/bin/env bash
# Offline checks: CloudFormation lint, shell syntax, JSON validity, controls.txt format,
# and that every parameter scripts/deploy.sh passes exists in the target template.
# No AWS calls. Exit non-zero on any failure.
set -uo pipefail
cd "$(dirname "$0")/.."
fail=0; ok() { printf '  ok   %s\n' "$*"; }; bad() { printf '  FAIL %s\n' "$*"; fail=1; }

echo "cfn-lint"
if command -v cfn-lint >/dev/null; then
  if cfn-lint layer*/*.yaml layer1-governance/policies/*.yaml; then ok "all templates"; else bad "cfn-lint"; fi
else bad "cfn-lint not installed (pip install cfn-lint)"; fi

echo "shell syntax"
for f in scripts/*.sh scripts/lib/*.sh tests/*.sh; do bash -n "$f" && ok "$f" || bad "$f"; done
if command -v shellcheck >/dev/null; then
  shellcheck -x -S warning scripts/*.sh scripts/lib/*.sh && ok shellcheck || bad shellcheck
else echo "  skip shellcheck (not installed)"; fi

echo "json"
for f in layer1-governance/policies/*.json; do python3 -m json.tool "$f" >/dev/null && ok "$f" || bad "$f"; done

echo "controls.txt"
if python3 - <<'PY'
import re,sys
bad=0
for n,l in enumerate(open("layer1-governance/controls.txt"),1):
    if not l.strip() or l.startswith("#"): continue
    p=l.rstrip("\n").split("|")
    if len(p)!=3 or not re.fullmatch(r"[0-9a-z]{20,30}",p[0]):
        print(f"  line {n}: bad format: {l.strip()}"); bad=1
sys.exit(bad)
PY
then ok "format"; else bad "controls.txt"; fi

echo "config defaults"
if bash -c '. config/defaults.env' 2>/dev/null; then ok "defaults.env sources cleanly"; else bad "defaults.env"; fi
if grep -rEn "AKIA[0-9A-Z]{16}|aws_secret_access_key" -I . 2>/dev/null \
     | grep -v -e '^./.git/' -e '^./tests/lint.sh' | grep -q .; then bad "possible secret committed"; else ok "no obvious secrets"; fi

echo "config.env.example documents every default"
missing=$(python3 - <<'PY'
import re
d=set(re.findall(r':\s*"\$\{([A-Z0-9_]+):=', open("config/defaults.env").read()))
e=set(re.findall(r'^#?\s*([A-Z0-9_]+)=', open("config.env.example").read(), re.M))
print(" ".join(sorted(d-e)))
PY
)
if [[ -z "$missing" ]]; then ok "all settings listed"; else bad "undocumented settings: $missing"; fi

echo "script -> template parameters"
python3 - <<'PY' || fail=1
import re,glob,sys
params={}
for f in glob.glob("layer*/**/*.yaml",recursive=True):
    s=open(f).read(); m=re.search(r"^Parameters:\n(.*?)(?=^\S)",s,re.S|re.M)
    params[f]=set(re.findall(r"^  ([A-Za-z0-9]+):",m.group(1),re.M)) if m else set()
src=open("scripts/deploy.sh").read()
bad=0
# one call = from the cfn_deploy/stackset_ensure word to the first line not ending in a backslash
for m in re.finditer(r"(?:cfn_deploy|stackset_ensure)\b[^\n]*(?:\\\n[^\n]*)*",src):
    call=m.group(0)
    t=re.search(r"(layer[0-9][^\s\"]+\.yaml)",call)
    if not t or t.group(1) not in params: continue
    keys=set(re.findall(r"(?<![A-Za-z_])([A-Z][A-Za-z0-9]+)=",call))-{"AWS_DEFAULT_REGION"}
    keys|=set(re.findall(r"ParameterKey=([A-Za-z0-9]+)",call))
    keys-={"ParameterKey","ParameterValue"}
    miss=keys-params[t.group(1)]
    if miss: print("  FAIL",t.group(1),"missing:",sorted(miss)); bad=1
    else: print("  ok  ",t.group(1))
sys.exit(bad)
PY
exit $fail
