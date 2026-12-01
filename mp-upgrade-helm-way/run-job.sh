#!/usr/bin/env bash
# Runs the upgrade (or rollback) Job and follows its log.
#
#   ./run-job.sh upgrade <chart-version>      e.g.  ./run-job.sh upgrade 1.14.3005
#   ./run-job.sh rollback [revision]          no revision = the previous one (see `helm history mp -n tsb`)
#
# It: builds job/mp-values.yaml, writes the choice into job/config.yaml (commit it as the record of the run),
# checks that the Secret mp-secrets-values exists, deletes the previous Job and applies job/.
# KUBE_CONTEXT=<name> selects a kubectl context.
set -euo pipefail
cd "$(dirname "$0")"

ACTION=${1:-}
case "$ACTION" in
  upgrade)  VERSION=${2:?usage: $0 upgrade <chart-version>}; REVISION="" ;;
  rollback) VERSION=""; REVISION=${2:-} ;;
  *) sed -n '2,8p' "$0"; exit 2 ;;
esac
for t in kubectl yq; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done
K=(kubectl)
[ -n "${KUBE_CONTEXT:-}" ] && K+=(--context "$KUBE_CONTEXT")

if [ "$ACTION" = "upgrade" ]; then
  ./make-values.sh "$VERSION"
  yq -i ".data.CHART_VERSION = \"$VERSION\"" job/config.yaml
fi
yq -i ".data.ACTION = \"$ACTION\" | .data.ROLLBACK_REVISION = \"$REVISION\"" job/config.yaml

"${K[@]}" apply -f job/namespace.yaml >/dev/null
if ! "${K[@]}" -n mp-upgrade get secret mp-secrets-values >/dev/null 2>&1; then
  cat >&2 <<'MSG'
The Secret mp-secrets-values does not exist. Create it from your secrets file (never from Git):
  kubectl -n mp-upgrade create secret generic mp-secrets-values --from-file=secrets-values.yaml=$HOME/mp-secrets-values.yaml
MSG
  exit 1
fi

"${K[@]}" -n mp-upgrade delete job mp-upgrade --ignore-not-found --wait=true
"${K[@]}" apply -k job/
echo "waiting for the pod..."
"${K[@]}" -n mp-upgrade wait pod -l job-name=mp-upgrade --for=condition=Ready --timeout=300s 2>/dev/null || true
"${K[@]}" -n mp-upgrade logs -f job/mp-upgrade || true

if "${K[@]}" -n mp-upgrade wait --for=condition=complete job/mp-upgrade --timeout=30s >/dev/null 2>&1; then
  echo "Job succeeded."
else
  echo "Job did NOT succeed. Read the log above, then 'helm list -n tsb' and 'helm history mp -n tsb'." >&2
  exit 1
fi
