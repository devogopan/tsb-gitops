#!/usr/bin/env bash
# Stops a version change that versions.yaml does not allow.
#
#   ./check-hop.sh <env> [from-version]
#
# to   = the version in environments/<env>/active.yaml in your working tree (what you are about to commit)
# from = the argument, or the version in the last commit (git HEAD)
# Passes when the version did not change, or when `to` lists `from` under hops: in versions.yaml.
# Also checks that manifests/<env>/<to>/ and values/<env>/<to>.yaml exist. Run it before you commit active.yaml and in CI.
set -euo pipefail
[ $# -ge 1 ] && [ $# -le 2 ] || { sed -n '2,10p' "$0"; exit 2; }
ENV=$1; FROM=${2:-}
cd "$(dirname "$0")"
command -v yq >/dev/null || { echo "missing tool: yq" >&2; exit 1; }
ACTIVE=environments/$ENV/active.yaml
[ -f "$ACTIVE" ] || { echo "$ACTIVE not found: environment $ENV is not deployed by Argo CD" >&2; exit 1; }
TO=$(yq -r '.version' "$ACTIVE")
[ -n "$TO" ] && [ "$TO" != "null" ] || { echo "$ACTIVE has no version" >&2; exit 1; }

yq -r '.versions[]' versions.yaml | grep -x "$TO" >/dev/null || { echo "FAIL: $TO is not in versions.yaml" >&2; exit 1; }
[ -d "manifests/$ENV/$TO" ] && [ -n "$(ls manifests/$ENV/$TO 2>/dev/null)" ] || { echo "FAIL: manifests/$ENV/$TO/ is missing. Run ./render.sh $ENV $TO" >&2; exit 1; }
[ -f "values/$ENV/$TO.yaml" ] || { echo "FAIL: values/$ENV/$TO.yaml is missing. Run ./render.sh $ENV $TO" >&2; exit 1; }

if [ -z "$FROM" ]; then
  if git rev-parse --git-dir >/dev/null 2>&1 && PREFIX=$(git rev-parse --show-prefix) \
     && OLD=$(git show "HEAD:${PREFIX}$ACTIVE" 2>/dev/null); then
    FROM=$(echo "$OLD" | yq -r '.version')
  else
    echo "no committed version of $ACTIVE to compare with (new environment?). $TO exists and is rendered: OK"; exit 0
  fi
fi
if [ "$FROM" = "$TO" ]; then echo "no change: $ENV stays on $TO"; exit 0; fi
if yq -r ".hops[\"$TO\"][]" versions.yaml 2>/dev/null | grep -x "$FROM" >/dev/null; then
  echo "OK: $ENV $FROM -> $TO is an allowed hop"
else
  echo "FAIL: $FROM -> $TO is not an allowed hop. $TO may be entered from: $(yq -r ".hops[\"$TO\"] | join(\", \")" versions.yaml)" >&2
  echo "      (hops: in versions.yaml. Change it only if the support matrix really allows this hop.)" >&2
  exit 1
fi
