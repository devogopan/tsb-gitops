#!/usr/bin/env bash
# Offline checks of the MP upgrade (the render pipeline copy, the rendered manifests, the Application and its project). Needs kubectl, yq, jq.
#   ./test.sh            everything, including "a fresh render equals what is committed" (downloads the chart: needs network)
#   ./test.sh --quick    only the checks on the committed files (no network)
# The one version: versions.yaml of this folder. Every folder of the upgrade that names a version must say the same.
set -u
cd "$(dirname "$0")"
QUICK=""; [ "${1:-}" = "--quick" ] && QUICK=1
PASS=0; FAIL=0
section() { echo; echo "== $1"; }
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL $1"; [ -z "${2:-}" ] || echo "       $2"; }
yes()  { local n=$1; shift; if "$@" >/dev/null 2>&1; then ok; else bad "$n"; fi; }
no()   { local n=$1; shift; if "$@" >/dev/null 2>&1; then bad "$n"; else ok; fi; }
eq()   { if [ "$3" = "$2" ]; then ok; else bad "$1" "expected '$2', got '$3'"; fi; }
for t in kubectl yq jq; do command -v $t >/dev/null || { echo "missing tool: $t"; exit 1; }; done

APP=argocd/mp-upgrade-application.yaml
PRJ=argocd/appproject.yaml
ENV=in-cluster
V=$(yq -r '.versions[0]' versions.yaml)
M=manifests/$ENV/$V

section "1 the one version"
eq  "versions.yaml lists exactly one version"        "1" "$(yq -r '.versions | length' versions.yaml)"
yes "the version is x.y.z"                           sh -c "printf '%s' '$V' | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'"
yes "versions.yaml, the environment values and the customization files exist" sh -c "test -f environments/$ENV/values.yaml && yq -r '(.common // [])[], (.families[] // [])[]' versions.yaml | while read -r f; do test -f \"\$f\" || exit 1; done"
eq  "only one version folder is rendered"            "1" "$(ls manifests/$ENV | wc -l | tr -d ' ')"
eq  "the rendered folder is that version"            "$V" "$(ls manifests/$ENV)"
eq  "values/ holds only that version"                "$V.yaml" "$(ls values/$ENV)"
eq  "Application path is the rendered folder"        "mp-upgrade-argoCD-way/upgrade/$M" "$(yq -r '.spec.source.path' $APP)"
yes "the path exists in this folder"                 test -d "$M"
eq  "preflight: TSB_VERSION is the version"          "$V" "$(yq -r 'select(.kind == "ConfigMap" and .metadata.name == "version-skew-config") | .data.TSB_VERSION' ../preflight/clusters/$ENV/config.yaml | grep -v '^---$')"
eq  "postflight: TARGET_VERSION is the version"      "$V" "$(yq -r '.data.TARGET_VERSION' ../postflight/clusters/$ENV/config.yaml)"
eq  "image-sync: VERSION is the version"             "$V" "$(yq -r '.data.VERSION' ../image-sync/clusters/$ENV/config.yaml)"

section "2 rendered manifests"
eq  "7 objects"                                      "7" "$(ls $M | wc -l | tr -d ' ')"
eq  "no Secret"                                      "0" "$(cat $M/*.yaml | yq -N '.kind' | grep -cx Secret)"
eq  "operator image tag is the version"              "$V" "$(yq -r '.spec.template.spec.containers[0].image | sub(".*:"; "")' $M/deployment.yaml)"
eq  "CRD is in wave -5"                              "-5" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $M/crd.yaml)"
eq  "ManagementPlane CR is in wave 10"               "10" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $M/mpcr.yaml)"
eq  "the operator is in wave 0 (no annotation)"      "null" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $M/deployment.yaml)"
eq  "every namespaced object is in tsb"              "0" "$(cat $M/*.yaml | yq -N 'select(.metadata.namespace != null and .metadata.namespace != "tsb") | .kind' | grep -vc '^$')"
eq  "the customization is applied (certIssuer.defaultIssuer, no selfSigned)" "true false" "$(yq -r '((.spec.certIssuer.defaultIssuer | has("selfSigned")) | tostring) + " " + ((.spec.certIssuer | has("selfSigned")) | tostring)' $M/mpcr.yaml)"
eq  "OAP is scaled to 0 in the CR (lab values)"      "0" "$(yq -r '.spec.components.oap.kubeSpec.overlays[]? | select(.apiVersion == "apps/v1" and .kind == "Deployment" and .name == "oap") | .patches[] | select(.path == "spec.replicas") | .value' $M/mpcr.yaml)"

section "3 the Application"
eq  "name (not mp: the install's Application)"       "mp-upgrade-in-cluster" "$(yq -r '.metadata.name' $APP)"
eq  "its own project"                                "mp-upgrade-apply" "$(yq -r '.spec.project' $APP)"
eq  "the project file is that project"               "mp-upgrade-apply" "$(yq -r '.metadata.name' $PRJ)"
no  "not an install project"                         sh -c "yq -r '.spec.project' $APP | grep -Eqx 'tsb|mp-install-prereqs|cp-install|default|mp-upgrade'"
eq  "manual sync"                                    "null" "$(yq '.spec.syncPolicy.automated' $APP)"
eq  "no finalizer (deleting it leaves the MP running)" "null" "$(yq '.metadata.finalizers' $APP)"
eq  "no prune"                                       "null" "$(yq '.spec.syncPolicy.automated.prune' $APP)"
eq  "labels flow, plane, stage"                      "upgrade mp upgrade" "$(yq -r '.metadata.labels["tetrate.io/flow"] + " " + .metadata.labels["tetrate.io/plane"] + " " + .metadata.labels["tetrate.io/stage"]' $APP)"
eq  "destination is tsb"                             "tsb" "$(yq -r '.spec.destination.namespace' $APP)"
eq  "the status of the CR is ignored"                "/status" "$(yq -r '.spec.ignoreDifferences[] | select(.kind == "ManagementPlane") | .jsonPointers[0]' $APP)"
no  "no CreateNamespace (an upgrade: the namespace exists)" sh -c "yq -r '.spec.syncPolicy.syncOptions[]' $APP | grep -q CreateNamespace"

section "4 the project"
eq  "only the namespace tsb"                         "tsb" "$(yq -r '.spec.destinations[].namespace' $PRJ | sort -u | tr '\n' ' ' | sed 's/ $//')"
eq  "only this repo"                                 "$(yq -r '.spec.source.repoURL' $APP)" "$(yq -r '.spec.sourceRepos | join(" ")' $PRJ)"
no  "no Secret and no wildcard kind"                 sh -c "yq -r '(.spec.namespaceResourceWhitelist + .spec.clusterResourceWhitelist)[] | .kind' $PRJ | grep -Eqx 'Secret|\*'"
no  "no Namespace kind"                              sh -c "yq -r '(.spec.namespaceResourceWhitelist + .spec.clusterResourceWhitelist)[] | .kind' $PRJ | grep -qx Namespace"
for f in $M/*.yaml; do
  k=$(yq -r '.kind' $f); g=$(yq -r '.apiVersion | select(contains("/")) | sub("/.*"; "")' $f); g=${g:-}
  yes "the project allows $k ($(basename $f))"       sh -c "yq -r '(.spec.namespaceResourceWhitelist + .spec.clusterResourceWhitelist)[] | select(.kind == \"$k\") | .group' $PRJ | grep -qx \"$g\" || { [ -z \"$g\" ] && yq -r '(.spec.namespaceResourceWhitelist + .spec.clusterResourceWhitelist)[] | select(.kind == \"$k\") | .group' $PRJ | grep -qx ''; }"
done

section "5 separate from the install"
no  "no setting of this folder points into mp-install-argoCD-way (comments may name it)" sh -c "cat argocd/*.yaml versions.yaml render.sh apply-customization.sh | grep -v '^ *#' | grep -n 'mp-install-argoCD-way'"
yes "render.sh has its own versions.yaml"            grep -q 'versions.yaml' render.sh

section "7 set-version.sh (on a copy, edit only)"
yes "set-version.sh is executable and has valid syntax" sh -c "test -x set-version.sh && bash -n set-version.sh"
SV=$(mktemp -d); mkdir -p $SV/upgrade; cp versions.yaml set-version.sh $SV/upgrade/; cp -R argocd $SV/upgrade/
for d in image-sync preflight postflight; do mkdir -p $SV/$d; cp -R ../$d/clusters $SV/$d/; done
( cd $SV/upgrade && ./set-version.sh 1.14.3099 --no-render >/dev/null 2>&1 )
eq  "a new version is written to the five places"   "5" "$(grep -rl '1.14.3099' $SV | wc -l | tr -d ' ')"
eq  "the preflight TSB_VERSION is the new one"      "1.14.3099" "$(yq -r 'select(.metadata.name == "version-skew-config") | .data.TSB_VERSION' $SV/preflight/clusters/in-cluster/config.yaml | grep -v '^---$')"
eq  "what runs now (MP_VERSION, CP_VERSIONS) is not touched" "$(yq -r 'select(.metadata.name == "version-skew-config") | .data.MP_VERSION + " " + .data.CP_VERSIONS' ../preflight/clusters/in-cluster/config.yaml | grep -v '^---$')" "$(yq -r 'select(.metadata.name == "version-skew-config") | .data.MP_VERSION + " " + .data.CP_VERSIONS' $SV/preflight/clusters/in-cluster/config.yaml | grep -v '^---$')"
perl -pi -e 's/TARGET_VERSION: "1.14.3099"/TARGET_VERSION: "9.9.9"/' $SV/postflight/clusters/in-cluster/config.yaml
( cd $SV/upgrade && ./set-version.sh 1.14.3100 --no-render >/dev/null 2>&1 ); rc=$?
eq  "one place that does not name the old version: it refuses, and changes nothing" "0" "$(grep -rl '1.14.3100' $SV | wc -l | tr -d ' ')"
no  "a version that is not x.y.z is refused"        sh -c "cd $SV/upgrade && ./set-version.sh 1.14 --no-render"
/bin/rm -rf $SV

section "8 kubectl commands in the upgrade docs use the full type name"
# On a cluster with another "Application" CRD, "kubectl get application" looks at that one. The full name always means Argo CD's.
no  "no kubectl command uses application(s) without .argoproj.io" sh -c "grep -nE 'kubectl[^#]*(get|delete|patch|describe|edit|label) +(-n +argocd +)?applications?( |\$|\`)' ../UPGRADE-MP.md ../../RUN-ALL.md argocd/*.yaml ../*/clusters/*/application.yaml | grep -v 'applications.argoproj.io'"

if [ -z "$QUICK" ]; then
  section "6 a fresh render equals what is committed"
  yes "render.sh --check"                            ./render.sh --check
fi

echo
if [ "$FAIL" = 0 ]; then echo "ALL $PASS CHECKS PASSED"; exit 0; fi
echo "$FAIL FAILED, $PASS passed"; exit 1
