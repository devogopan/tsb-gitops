#!/bin/sh
# Runs inside the Job (alpine/k8s: busybox sh). Settings come from the ConfigMap mp-upgrade-config.
set -eu

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
fail() { log "FAILED: $*"; exit 1; }

for t in helm kubectl yq; do command -v "$t" >/dev/null || fail "missing tool in image: $t"; done
for v in ACTION RELEASE NAMESPACE CHART CHART_REPO CHART_VERSION HELM_TIMEOUT; do
  eval "val=\${$v:-}"
  [ -n "$val" ] || fail "$v is not set"
done
ROLLBACK_REVISION=${ROLLBACK_REVISION:-}
HELM_ATOMIC=${HELM_ATOMIC:-true}
VALUES=/values/mp-values.yaml
SECRETS=/secrets/secrets-values.yaml
TMP=/tmp/mp-upgrade
mkdir -p "$TMP"

log "action=$ACTION release=$RELEASE namespace=$NAMESPACE chart=$CHART_VERSION"
helm list -n "$NAMESPACE" -f "^$RELEASE\$" | grep -q "^$RELEASE" || fail "no Helm release $RELEASE in namespace $NAMESPACE"
log "release before:"
helm list -n "$NAMESPACE" -f "^$RELEASE\$"
helm history "$RELEASE" -n "$NAMESPACE" | tail -5

secret_names() { yq -N -r 'select(.kind == "Secret") | .metadata.name' | sort -u; }

case "$ACTION" in
  upgrade)
    [ -s "$VALUES" ] || fail "$VALUES is missing or empty"
    [ -s "$SECRETS" ] || fail "$SECRETS is missing: create the Secret mp-secrets-values (README)"
    yq -e '.secrets' "$SECRETS" >/dev/null 2>&1 || fail "$SECRETS has no top-level 'secrets:' key"
    if yq -e '.secrets' "$VALUES" >/dev/null 2>&1; then fail "$VALUES must not contain secrets"; fi

    # The chart renders its Secrets only when secrets: is given. Without it Helm would delete the live ones.
    helm get manifest "$RELEASE" -n "$NAMESPACE" | secret_names > "$TMP/secrets-now"
    helm template "$RELEASE" "$CHART" --repo "$CHART_REPO" --version "$CHART_VERSION" -n "$NAMESPACE" \
      -f "$VALUES" -f "$SECRETS" | secret_names > "$TMP/secrets-new"
    comm -23 "$TMP/secrets-now" "$TMP/secrets-new" | sed '/^$/d' > "$TMP/secrets-gone"
    if [ -s "$TMP/secrets-gone" ]; then
      log "Helm would delete these Secrets of the current release:"; sed 's/^/  /' "$TMP/secrets-gone"
      fail "add the missing entries to the Secret mp-secrets-values"
    fi

    if [ "$HELM_ATOMIC" = "true" ]; then WAIT="--atomic"; else WAIT="--wait"; fi
    log "helm upgrade to $CHART_VERSION ($WAIT, timeout $HELM_TIMEOUT)"
    helm upgrade "$RELEASE" "$CHART" --repo "$CHART_REPO" --version "$CHART_VERSION" -n "$NAMESPACE" \
      -f "$VALUES" -f "$SECRETS" $WAIT --timeout "$HELM_TIMEOUT"
    ;;
  rollback)
    if [ -n "$ROLLBACK_REVISION" ]; then
      log "helm rollback to revision $ROLLBACK_REVISION"
      helm rollback "$RELEASE" "$ROLLBACK_REVISION" -n "$NAMESPACE" --wait --timeout "$HELM_TIMEOUT"
    else
      log "helm rollback to the previous revision"
      helm rollback "$RELEASE" -n "$NAMESPACE" --wait --timeout "$HELM_TIMEOUT"
    fi
    ;;
  *)
    fail "ACTION must be upgrade or rollback, got '$ACTION'"
    ;;
esac

log "release after:"
helm list -n "$NAMESPACE" -f "^$RELEASE\$"
helm history "$RELEASE" -n "$NAMESPACE" | tail -3
log "operator and component images in $NAMESPACE:"
kubectl -n "$NAMESPACE" get deploy -o custom-columns=NAME:.metadata.name,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[0].image
log "DONE. This means helm finished and the operator Deployment is ready. It does not mean TSB has finished upgrading:"
log "watch the pods and the ManagementPlane status (README)."
