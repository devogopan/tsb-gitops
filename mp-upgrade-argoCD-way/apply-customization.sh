#!/usr/bin/env bash
# Applies ONE customization file to a Helm values file, in place.
#
#   ./apply-customization.sh <customization-file> <values-file>
#
# Two kinds of customization file, told apart by the extension:
#   *.yaml   a partial values file. Only a top-level `spec:` is allowed. It is deep-merged into <values-file>:
#            maps merge key by key, lists are appended, scalars are replaced.
#   *.yq     a plain yq expression, run against <values-file>. For changes a merge cannot express (rename, move, delete).
# Anything else, a second YAML document, or a `secrets:` key is refused. There is no templating and no scripting.
set -euo pipefail
[ $# = 2 ] || { sed -n '2,12p' "$0" >&2; exit 2; }
CUSTOM=$1; VALUES=$2
command -v yq >/dev/null || { echo "missing tool: yq" >&2; exit 1; }
[ -f "$CUSTOM" ] || { echo "customization file not found: $CUSTOM" >&2; exit 1; }
[ -f "$VALUES" ] || { echo "values file not found: $VALUES" >&2; exit 1; }
[ "$(yq 'documentIndex' "$VALUES" | sort -u | wc -l | tr -d ' ')" = "1" ] || { echo "$VALUES has more than one YAML document" >&2; exit 1; }

case "$CUSTOM" in
  *.yaml)
    [ "$(yq 'documentIndex' "$CUSTOM" | sort -u | wc -l | tr -d ' ')" = "1" ] || { echo "$CUSTOM has more than one YAML document" >&2; exit 1; }
    [ "$(yq 'tag' "$CUSTOM")" = "!!map" ] || { echo "$CUSTOM is not a YAML map" >&2; exit 1; }
    keys=$(yq -r 'keys | join(",")' "$CUSTOM")
    [ "$keys" = "spec" ] || { echo "$CUSTOM: only a top-level 'spec:' is allowed, found: $keys" >&2; exit 1; }
    tmp=$(mktemp)
    yq eval-all '. as $i ireduce ({}; . *+ $i)' "$VALUES" "$CUSTOM" > "$tmp"
    cat "$tmp" > "$VALUES"; rm -f "$tmp"
    ;;
  *.yq)
    yq eval --from-file "$CUSTOM" -i "$VALUES"
    ;;
  *) echo "unknown customization type: $CUSTOM (use .yaml or .yq)" >&2; exit 1 ;;
esac
if yq -e '.secrets' "$VALUES" >/dev/null 2>&1; then echo "$CUSTOM produced a 'secrets:' key. Refused." >&2; exit 1; fi
echo "applied $CUSTOM"
