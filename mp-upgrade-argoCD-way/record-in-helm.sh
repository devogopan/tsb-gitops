#!/usr/bin/env bash
# The "fake" helm upgrade: makes `helm list` show the version that Argo CD has already deployed.
#
#   SECRETS_MODE=keep ./record-in-helm.sh <env> <version>                      (recommended, see README "Protect the existing Secrets")
#   SECRETS_VALUES=/path/to/secrets-values.yaml ./record-in-helm.sh <env> <version>    (alternative)
#
# Run it AFTER the Argo CD sync has finished and the Application is Synced and Healthy. Argo CD has already put the new
# manifests in the cluster, so Helm finds (almost) nothing to change and only writes a new release revision
# (sh.helm.release.v1.mp.vN). It is a real `helm upgrade`, with the same values Argo CD used (values/<env>/<version>.yaml).
# It refuses to run unless environments/<env>/active.yaml already says <version>.
#
# The Secrets problem: the chart renders its Secrets (postgres-credentials, elastic-credentials, admin-credentials, ...) only
# when `secrets:` is in the values. Without it, Helm sees the live Secrets as removed from the release and DELETES them.
# Two ways to be safe, and the script insists on one of them:
#   SECRETS_MODE=keep      you annotated the live Secrets with helm.sh/resource-policy=keep (manual, once). Helm then leaves
#                          them alone. The script checks every Secret of the current release has the annotation.
#   SECRETS_VALUES=<file>  a file with the `secrets:` block of your original values (never in Git). Helm re-applies the
#                          Secrets with the same contents (the chart's lookup() keeps the existing passwords).
#
# Variables
#   RELEASE          default mp         NAMESPACE   default tsb
#   CHART_REPO       default https://charts.dl.tetrate.io/public/helm/charts/
#   ARGOCD_APP       default: appName of environments/<env>/active.yaml      ARGOCD_NS   default argocd
#   DRY_RUN=1        helm upgrade --dry-run=server only, nothing is written
set -euo pipefail

ENV=${1:?usage: SECRETS_MODE=keep $0 <env> <version>   (or SECRETS_VALUES=<file>)}
VERSION=${2:?usage: SECRETS_MODE=keep $0 <env> <version>   (or SECRETS_VALUES=<file>)}
CHART=managementplane
CHART_REPO=${CHART_REPO:-https://charts.dl.tetrate.io/public/helm/charts/}
RELEASE=${RELEASE:-mp}
NAMESPACE=${NAMESPACE:-tsb}
ARGOCD_NS=${ARGOCD_NS:-argocd}
cd "$(dirname "$0")"
for t in helm kubectl yq; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done
ACTIVE=environments/$ENV/active.yaml
[ -f "$ACTIVE" ] || { echo "$ACTIVE not found: environment $ENV is not deployed by Argo CD" >&2; exit 1; }
ARGOCD_APP=${ARGOCD_APP:-$(yq -r '.appName' "$ACTIVE")}

VALUES=values/$ENV/$VERSION.yaml
[ -f "$VALUES" ] || { echo "$VALUES not found. Run ./render.sh $ENV $VERSION first." >&2; exit 1; }
WANT=$(yq -r '.version' "$ACTIVE")
[ "$WANT" = "$VERSION" ] || { echo "$ACTIVE says version $WANT, not $VERSION. Record the version Argo CD is deploying." >&2; exit 1; }
if yq -e '.secrets' "$VALUES" >/dev/null 2>&1; then echo "$VALUES must not contain secrets" >&2; exit 1; fi

if [ -n "${SECRETS_VALUES:-}" ]; then
  MODE=values
  [ -f "$SECRETS_VALUES" ] || { echo "SECRETS_VALUES file not found: $SECRETS_VALUES" >&2; exit 1; }
  yq -e '.secrets' "$SECRETS_VALUES" >/dev/null 2>&1 || { echo "$SECRETS_VALUES has no top-level 'secrets:' key" >&2; exit 1; }
elif [ "${SECRETS_MODE:-}" = "keep" ]; then
  MODE=keep
else
  echo "Choose how the Secrets are protected from Helm: SECRETS_MODE=keep (annotated Secrets) or SECRETS_VALUES=<file>. See README." >&2
  exit 1
fi

# 1. Argo CD must be done
STATE=$(kubectl -n "$ARGOCD_NS" get applications.argoproj.io "$ARGOCD_APP" -o jsonpath='{.status.sync.status} {.status.health.status}')
[ "$STATE" = "Synced Healthy" ] || { echo "Argo CD Application $ARGOCD_APP is '$STATE', expected 'Synced Healthy'. Wait or fix it first." >&2; exit 1; }

# 2. the operator in the cluster must already be the version we are about to record
LIVE=$(kubectl -n "$NAMESPACE" get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[*].image}{"\n"}{end}' | grep 'tsboperator-server:' || true)
echo "$LIVE" | grep -q "tsboperator-server:$VERSION" || {
  echo "the operator image in $NAMESPACE is not $VERSION (found: ${LIVE:-none}). Sync Argo CD first." >&2; exit 1; }

# 3. no Secret of the current release may be deleted
CUR=$(helm get manifest "$RELEASE" -n "$NAMESPACE" | yq -N -r 'select(.kind == "Secret") | .metadata.name' | sort -u | sed '/^$/d')
ARGS=(upgrade "$RELEASE" "$CHART" --repo "$CHART_REPO" --version "$VERSION" -n "$NAMESPACE" -f "$VALUES")
if [ "$MODE" = "values" ]; then
  NEW=$(helm template "$RELEASE" "$CHART" --repo "$CHART_REPO" --version "$VERSION" -n "$NAMESPACE" \
          -f "$VALUES" -f "$SECRETS_VALUES" --no-hooks | yq -N -r 'select(.kind == "Secret") | .metadata.name' | sort -u | sed '/^$/d')
  GONE=$(comm -23 <(echo "$CUR") <(echo "$NEW") || true)
  if [ -n "$GONE" ]; then
    echo "Helm would delete these Secrets of the current release:" >&2
    echo "$GONE" | sed 's/^/  /' >&2
    echo "add the missing entries to SECRETS_VALUES and run again." >&2
    exit 1
  fi
  ARGS+=(-f "$SECRETS_VALUES")
else
  UNPROTECTED=""
  for s in $CUR; do
    POLICY=$(kubectl -n "$NAMESPACE" get secret "$s" -o jsonpath='{.metadata.annotations.helm\.sh/resource-policy}' 2>/dev/null || true)
    [ "$POLICY" = "keep" ] || UNPROTECTED="$UNPROTECTED $s"
  done
  if [ -n "$UNPROTECTED" ]; then
    echo "Helm would delete these Secrets: not found, or without the annotation helm.sh/resource-policy=keep:" >&2
    for s in $UNPROTECTED; do echo "  $s" >&2; done
    echo "annotate them (README, \"Protect the Secrets\") and run again." >&2
    exit 1
  fi
  echo "Secrets kept by annotation: $(echo $CUR)"
fi
ARGS+=(--no-hooks --take-ownership --timeout 5m)

echo "release before:"; helm list -n "$NAMESPACE" -f "^$RELEASE\$"
[ "${DRY_RUN:-}" = "1" ] && ARGS+=(--dry-run=server)
helm "${ARGS[@]}"

[ "${DRY_RUN:-}" = "1" ] && { echo "dry run only, nothing written"; exit 0; }
echo "release after:"; helm list -n "$NAMESPACE" -f "^$RELEASE\$"
helm history "$RELEASE" -n "$NAMESPACE" | tail -3
kubectl -n "$ARGOCD_NS" get applications.argoproj.io "$ARGOCD_APP" -o jsonpath='Argo CD: {.status.sync.status} {.status.health.status}{"\n"}'
