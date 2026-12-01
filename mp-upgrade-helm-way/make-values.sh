#!/usr/bin/env bash
# Builds job/mp-values.yaml, the values file the upgrade Job gives to `helm upgrade`.
#
#   ./make-values.sh <chart-version>        e.g.  ./make-values.sh 1.14.3005
#
# values/mp-values-base.yaml is copied, and for 1.14.x the tasks of mp-customization.yaml and mp-customization-extra.yaml are applied
# (see apply-customization.sh; OPENSEARCH_INSTANCE and OPENSEARCH_MTLS_CLIENT_CN are optional).
# The result has no secrets. The Job gets those from the Kubernetes Secret mp-secrets-values.
set -euo pipefail
VERSION=${1:?usage: $0 <chart-version>}
cd "$(dirname "$0")"
[ -f values/mp-values-base.yaml ] || { echo "values/mp-values-base.yaml is missing" >&2; exit 1; }
command -v yq >/dev/null || { echo "missing tool: yq" >&2; exit 1; }
if yq -e '.secrets' values/mp-values-base.yaml >/dev/null 2>&1; then
  echo "values/mp-values-base.yaml has a 'secrets:' block. Secrets must never be in Git." >&2; exit 1
fi
cp values/mp-values-base.yaml job/mp-values.yaml
case "$VERSION" in
  1.14.*) ./apply-customization.sh mp-customization.yaml job/mp-values.yaml
          ./apply-customization.sh mp-customization-extra.yaml job/mp-values.yaml ;;
  *)      echo "no customization for $VERSION (it applies to 1.14.x only)" ;;
esac
echo "wrote job/mp-values.yaml for $VERSION"
