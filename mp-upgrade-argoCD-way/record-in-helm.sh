#!/usr/bin/env bash
# The "fake" helm upgrade: makes `helm list` show the version that Argo CD has already deployed.
#
#   SECRETS_VALUES=/path/to/secrets-values.yaml ./record-in-helm.sh <chart-version>
#
# Run it AFTER the Argo CD sync has finished and the Application is Synced and Healthy. Argo CD has already put the new
# manifests in the cluster, so Helm finds (almost) nothing to change and only writes a new release revision
# (sh.helm.release.v1.mp.vN). It does the same real `helm upgrade` you would run by hand, with the same values.
#
# Why SECRETS_VALUES is required: the chart renders its Secrets only when `secrets:` is in the values. Without it Helm
# sees the live postgres-credentials, elastic-credentials and admin-credentials as removed from the release and DELETES
# them. The file is the `secrets:` block of your original values (never in Git). The chart's lookup() keeps the existing
# passwords. The script refuses to continue if any Secret of the current release would disappear.
#
# Variables
#   SECRETS_VALUES   required, a YAML file with a top-level `secrets:` key
#   RELEASE          default mp         NAMESPACE   default tsb
#   CHART_REPO       default https://charts.dl.tetrate.io/public/helm/charts/
#   ARGOCD_APP       default mp         ARGOCD_NS   default argocd
#   DRY_RUN=1        helm upgrade --dry-run=server only, nothing is written
set -euo pipefail

VERSION=${1:?usage: SECRETS_VALUES=<file> $0 <chart-version>}
CHART=managementplane
CHART_REPO=${CHART_REPO:-https://charts.dl.tetrate.io/public/helm/charts/}
RELEASE=${RELEASE:-mp}
NAMESPACE=${NAMESPACE:-tsb}
ARGOCD_APP=${ARGOCD_APP:-mp}
ARGOCD_NS=${ARGOCD_NS:-argocd}
cd "$(dirname "$0")"

for t in helm kubectl yq; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done
VALUES=values/mp-values-$VERSION.yaml
[ -f "$VALUES" ] || { echo "$VALUES not found. Run ./render.sh $VERSION first." >&2; exit 1; }
[ -n "${SECRETS_VALUES:-}" ] && [ -f "$SECRETS_VALUES" ] || { echo "set SECRETS_VALUES to your secrets values file" >&2; exit 1; }
yq -e '.secrets' "$SECRETS_VALUES" >/dev/null 2>&1 || { echo "$SECRETS_VALUES has no top-level 'secrets:' key" >&2; exit 1; }
if yq -e '.secrets' "$VALUES" >/dev/null 2>&1; then echo "$VALUES must not contain secrets" >&2; exit 1; fi

# 1. Argo CD must be done
STATE=$(kubectl -n "$ARGOCD_NS" get application "$ARGOCD_APP" -o jsonpath='{.status.sync.status} {.status.health.status}')
[ "$STATE" = "Synced Healthy" ] || { echo "Argo CD Application $ARGOCD_APP is '$STATE', expected 'Synced Healthy'. Wait or fix it first." >&2; exit 1; }

# 2. the operator in the cluster must already be the version we are about to record
LIVE=$(kubectl -n "$NAMESPACE" get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[*].image}{"\n"}{end}' | grep 'tsboperator-server:' || true)
echo "$LIVE" | grep -q "tsboperator-server:$VERSION" || {
  echo "the operator image in $NAMESPACE is not $VERSION (found: ${LIVE:-none}). Sync Argo CD first." >&2; exit 1; }

# 3. no Secret of the current release may disappear
CUR=$(helm get manifest "$RELEASE" -n "$NAMESPACE" | yq -N -r 'select(.kind == "Secret") | .metadata.name' | sort -u)
NEW=$(helm template "$RELEASE" "$CHART" --repo "$CHART_REPO" --version "$VERSION" -n "$NAMESPACE" \
        -f "$VALUES" -f "$SECRETS_VALUES" --no-hooks | yq -N -r 'select(.kind == "Secret") | .metadata.name' | sort -u)
GONE=$(comm -23 <(echo "$CUR") <(echo "$NEW") | sed '/^$/d' || true)
if [ -n "$GONE" ]; then
  echo "Helm would delete these Secrets of the current release:" >&2
  echo "$GONE" | sed 's/^/  /' >&2
  echo "add the missing entries to SECRETS_VALUES and run again." >&2
  exit 1
fi

echo "release before:"; helm list -n "$NAMESPACE" -f "^$RELEASE\$"

ARGS=(upgrade "$RELEASE" "$CHART" --repo "$CHART_REPO" --version "$VERSION" -n "$NAMESPACE"
      -f "$VALUES" -f "$SECRETS_VALUES" --no-hooks --take-ownership --timeout 5m)
[ "${DRY_RUN:-}" = "1" ] && ARGS+=(--dry-run=server)
helm "${ARGS[@]}"

[ "${DRY_RUN:-}" = "1" ] && { echo "dry run only, nothing written"; exit 0; }
echo "release after:"; helm list -n "$NAMESPACE" -f "^$RELEASE\$"
helm history "$RELEASE" -n "$NAMESPACE" | tail -3
kubectl -n "$ARGOCD_NS" get application "$ARGOCD_APP" -o jsonpath='Argo CD: {.status.sync.status} {.status.health.status}{"\n"}'
