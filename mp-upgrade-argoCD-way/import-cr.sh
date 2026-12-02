#!/usr/bin/env bash
# Turns a ManagementPlane CR exported from a cluster into an environment of this repo.
#
#   kubectl -n tsb get managementplane -o yaml > cr.yaml        (a single CR, or the List kubectl prints for -o yaml)
#   ./import-cr.sh cr.yaml <env> [--force]
#
# It creates environments/<env>/:
#   values.yaml   the CR's `spec` as Helm values, plus image.registry (taken from spec.hub: the chart needs it for the operator
#                 image) and managementPlaneName when the CR is not called "managementplane". No secrets, no status, no metadata.
# It does NOT create active.yaml. Without active.yaml the environment is only rendered, never deployed by Argo CD.
#
# Read values.yaml before you commit it. A CR export can hold internal host names, LDAP DNs, group names and registry names.
set -euo pipefail

[ $# -ge 2 ] && [ $# -le 3 ] || { sed -n '2,15p' "$0"; exit 2; }
CR=$1; ENV=$2; FORCE=${3:-}
cd "$(dirname "$0")"
command -v yq >/dev/null || { echo "missing tool: yq" >&2; exit 1; }
[ -f "$CR" ] || { echo "no such file: $CR" >&2; exit 1; }
case "$ENV" in *[!a-z0-9-]*|"") echo "environment names use lower-case letters, digits and '-' only" >&2; exit 1 ;; esac
DIR=environments/$ENV
if [ -f "$DIR/values.yaml" ] && [ "$FORCE" != "--force" ]; then
  echo "$DIR/values.yaml exists. Use --force to overwrite it." >&2; exit 1
fi

# one ManagementPlane out of a single object or a List
SEL='select(.kind == "ManagementPlane")'
if [ "$(yq 'select(.kind == "List") | .items | length' "$CR" | head -1)" != "" ]; then
  SEL='(select(.kind == "List") | .items[] | select(.kind == "ManagementPlane")) // select(.kind == "ManagementPlane")'
fi
COUNT=$(yq "[$SEL] | length" "$CR" | head -1)
[ "$COUNT" = "1" ] || { echo "expected exactly one ManagementPlane in $CR, found $COUNT" >&2; exit 1; }
HUB=$(yq "$SEL | .spec.hub // \"\"" "$CR")
[ -n "$HUB" ] || { echo "the CR has no spec.hub. Set image.registry by hand in $DIR/values.yaml afterwards." >&2; }
NAME=$(yq "$SEL | .metadata.name" "$CR")

mkdir -p "$DIR"
{
  echo "# Imported from a ManagementPlane CR (metadata.name: $NAME). Only .spec is kept."
  echo "# No secrets here, ever. This is a Helm values file for the managementplane chart."
  yq "$SEL | {\"image\": {\"registry\": (.spec.hub // \"\")}, \"spec\": .spec}" "$CR"
} > "$DIR/values.yaml"
if [ "$NAME" != "managementplane" ]; then
  yq -i ".managementPlaneName = \"$NAME\"" "$DIR/values.yaml"
fi
[ -n "$HUB" ] || yq -i 'del(.image)' "$DIR/values.yaml"
if yq -e '.secrets' "$DIR/values.yaml" >/dev/null 2>&1; then echo "values has a secrets key, remove it" >&2; exit 1; fi

echo "wrote $DIR/values.yaml ($(wc -l < "$DIR/values.yaml" | tr -d ' ') lines)"
echo "next: read it (internal names!), then ./render.sh $ENV --all and ./test.sh"
