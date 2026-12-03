#!/usr/bin/env bash
# Read-only check of a deployed environment against its active.yaml. Run it after every sync and after record-in-helm.sh.
#
#   ./verify.sh <env>                  check once
#   ./verify.sh <env> --wait 600       keep checking every 10 s until everything passes, or give up after 600 s
#
# It changes nothing. Checks (the version is the one in environments/<env>/active.yaml):
#   1 Argo CD      the Application is Synced and Healthy, and points at manifests/<env>/<version>
#   2 operator     the operator Deployment runs <registry>/tsboperator-server:<version>
#   3 images       every image of a tsb Deployment that carries a version-looking tag is reported (information)
#   4 pods         no pod is Pending, ImagePullBackOff, CrashLoopBackOff or otherwise not Running/Completed
#   5 CR status    the ManagementPlane reports tsbVersion v<version>, phase RUNNING-like (not FAILED), no component FAILED
#   6 Helm record  `helm list` shows managementplane-<version> (otherwise: run record-in-helm.sh)
#   6b markers     the customization marker in the CR (spec.components.frontEnvoy...annotations family) equals the version's family;
#                  information: the same marker on the live apiServer env, webUI pod annotation and envoy Service (does the operator pass it on?)
#   7 Secrets      resourceVersion of every Secret of the Helm release (compare before and after a step: it must not change)
# Variables: NAMESPACE (default tsb), ARGOCD_NS (default argocd), RELEASE (default mp)
set -uo pipefail
cd "$(dirname "$0")"
ENV=${1:-}; WAIT=0
[ -n "$ENV" ] || { sed -n '2,6p' "$0"; exit 2; }
[ "${2:-}" != "--wait" ] || WAIT=${3:?usage: $0 <env> --wait <seconds>}
NAMESPACE=${NAMESPACE:-tsb}; ARGOCD_NS=${ARGOCD_NS:-argocd}; RELEASE=${RELEASE:-mp}
for t in kubectl yq helm; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done
ACTIVE=environments/$ENV/active.yaml
[ -f "$ACTIVE" ] || { echo "$ACTIVE not found: environment $ENV is not deployed by Argo CD" >&2; exit 1; }
VERSION=$(yq -r '.version' "$ACTIVE"); APP=$(yq -r '.appName' "$ACTIVE")
REG=$(yq -r '.image.registry' "environments/$ENV/values.yaml")

run_checks() {
  FAILS=0
  say()  { printf '  %-5s %s\n' "$1" "$2"; }
  pass() { say ok "$1"; }
  fail() { say FAIL "$1"; FAILS=$((FAILS + 1)); }
  echo "verify $ENV: expecting $VERSION (Application $APP)"

  local st path
  st=$(kubectl -n "$ARGOCD_NS" get applications.argoproj.io "$APP" -o jsonpath='{.status.sync.status} {.status.health.status}' 2>&1)
  path=$(kubectl -n "$ARGOCD_NS" get applications.argoproj.io "$APP" -o jsonpath='{.spec.source.path}' 2>/dev/null)
  [ "$st" = "Synced Healthy" ] && pass "Argo CD: $st" || fail "Argo CD: '$st' (expected 'Synced Healthy')"
  case "$path" in */manifests/$ENV/$VERSION) pass "Argo CD path: $path" ;; *) fail "Argo CD path is '$path', expected .../manifests/$ENV/$VERSION (the ApplicationSet has not caught up, or active.yaml is not pushed)" ;; esac

  local img
  img=$(kubectl -n "$NAMESPACE" get deploy tsb-operator-management-plane -o jsonpath='{.spec.template.spec.containers[0].image}' 2>&1)
  [ "$img" = "$REG/tsboperator-server:$VERSION" ] && pass "operator image: $img" || fail "operator image: '$img' (expected $REG/tsboperator-server:$VERSION)"

  echo "  info  images in $NAMESPACE (distinct tags): $(kubectl -n "$NAMESPACE" get deploy -o jsonpath='{range .items[*]}{range .spec.template.spec.containers[*]}{.image}{"\n"}{end}{end}' 2>/dev/null | sed -E 's/.*://' | sort | uniq -c | awk '{printf "%s x%s  ", $2, $1}')"

  local bad
  bad=$(kubectl -n "$NAMESPACE" get pods --no-headers 2>&1 | awk '$3 != "Running" && $3 != "Completed" {print "    " $1 " " $3}')
  [ -z "$bad" ] && pass "pods: all Running or Completed" || { fail "pods not Running:"; echo "$bad"; }

  local cr tsbv phase failed
  cr=$(kubectl -n "$NAMESPACE" get managementplane -o yaml 2>/dev/null | yq '.items[0]' 2>/dev/null)
  tsbv=$(echo "$cr" | yq -r '.status.tsbVersion // "none"'); phase=$(echo "$cr" | yq -r '.status.phase // "none"')
  [ "$tsbv" = "v$VERSION" ] && pass "CR status.tsbVersion: $tsbv" || fail "CR status.tsbVersion: '$tsbv' (expected v$VERSION)"
  [ "$phase" != "FAILED" ] && [ "$phase" != "none" ] && pass "CR status.phase: $phase" || fail "CR status.phase: $phase"
  failed=$(echo "$cr" | yq -r '[.status.components | .. | select(tag == "!!map" and has("status")) | select(.status != "INSTALLED")] | length' 2>/dev/null)
  [ "$failed" = "0" ] && pass "CR components: all INSTALLED" || { fail "CR components not INSTALLED: $failed"; echo "$cr" | yq '.status.components' | sed 's/^/    /'; }

  local chart
  chart=$(helm list -n "$NAMESPACE" -f "^$RELEASE\$" -o json 2>/dev/null | yq -r '.[0].chart // "none"')
  [ "$chart" = "managementplane-$VERSION" ] && pass "helm list: $chart" || fail "helm list: '$chart' (expected managementplane-$VERSION: run record-in-helm.sh $ENV $VERSION)"

  local fam=${VERSION%.*} crfam
  crfam=$(echo "$cr" | yq -r '.spec.components.frontEnvoy.kubeSpec.service.annotations["gitops-upgrade-test/family"] // "none"')
  [ "$crfam" = "$fam" ] && pass "CR marker gitops-upgrade-test/family: $crfam" || fail "CR marker gitops-upgrade-test/family: '$crfam' (expected $fam)"
  echo "  info  live markers (expected family $fam; empty = the operator did not pass it on, or the object has another name):"
  echo "          apiServer env TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE = $(kubectl -n "$NAMESPACE" get deploy tsb -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE")].value}' 2>/dev/null)"
  echo "          webUI pod annotation family      = $(kubectl -n "$NAMESPACE" get deploy web -o jsonpath='{.spec.template.metadata.annotations["gitops-upgrade-test/family"]}' 2>/dev/null)"
  echo "          envoy Service annotations        = $(kubectl -n "$NAMESPACE" get svc envoy -o jsonpath='{.metadata.annotations}' 2>/dev/null)"

  echo "  info  what the values variant changes (og: envoy default image, n2ac 1, no tsb overlay args | test: envoy proxyv2:1.24.6, n2ac 0, tsb --max-grpc-stream-msg-size):"
  echo "          envoy image          = $(kubectl -n "$NAMESPACE" get deploy envoy -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)"
  echo "          n2ac replicas        = $(kubectl -n "$NAMESPACE" get deploy n2ac -o jsonpath='{.spec.replicas}' 2>/dev/null)"
  echo "          tsb max-grpc arg     = $(kubectl -n "$NAMESPACE" get deploy tsb -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null | grep -o 'max-grpc-stream-msg-size=[0-9]*')"
  echo "          operator errors      = $(kubectl -n "$NAMESPACE" logs deploy/tsb-operator-management-plane --since=10m 2>/dev/null | grep -c -i -E 'error|invalid|forbidden') (last 10 min; must be 0)"

  echo "  info  Secret resourceVersions (must not change across a step):"
  local s
  for s in $(helm get manifest "$RELEASE" -n "$NAMESPACE" 2>/dev/null | yq -N -r 'select(.kind == "Secret") | .metadata.name' | sort -u) admin-credentials elastic-credentials postgres-credentials; do
    echo "$s"
  done | sort -u | while read -r s; do
    echo "          $s=$(kubectl -n "$NAMESPACE" get secret "$s" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || echo missing)"
  done
  return $FAILS
}

if [ "$WAIT" = 0 ]; then run_checks; rc=$?; else
  end=$(( $(date +%s) + WAIT ))
  while :; do
    out=$(run_checks); rc=$?
    if [ "$rc" = 0 ] || [ "$(date +%s)" -ge "$end" ]; then echo "$out"; break; fi
    echo "  ... $rc check(s) failing, retrying in 10 s"; sleep 10
  done
fi
echo
[ "$rc" = 0 ] && echo "VERIFY PASSED for $ENV $VERSION" || { echo "VERIFY FAILED for $ENV $VERSION: $rc check(s)"; exit 1; }
