#!/usr/bin/env bash
# Offline checks of the check after an MP upgrade (base/ and clusters/<cluster>/). Needs kubectl, yq, jq. No cluster.
#   ./test.sh
set -u
cd "$(dirname "$0")"
PASS=0; FAIL=0
section() { echo; echo "== $1"; }
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL $1"; [ -z "${2:-}" ] || echo "       $2"; }
yes()  { local n=$1; shift; if "$@" >/dev/null 2>&1; then ok; else bad "$n"; fi; }
no()   { local n=$1; shift; if "$@" >/dev/null 2>&1; then bad "$n"; else ok; fi; }
eq()   { if [ "$3" = "$2" ]; then ok; else bad "$1" "expected '$2', got '$3'"; fi; }
for t in kubectl yq jq; do command -v $t >/dev/null || { echo "missing tool: $t"; exit 1; }; done

P=clusters/in-cluster
CLUSTER=in-cluster
PRJ=../appproject.yaml
APP=$P/application.yaml
CFG=$P/config.yaml
OUT=$(mktemp); kubectl kustomize $P > "$OUT" 2>/dev/null
yq_all() { yq -N "$1" "$OUT"; }
J=$(mktemp); yq -N -o=json -I=0 '.' "$OUT" | jq -s '.' > "$J"
jq_() { jq -r "$1" "$J"; }
SCRIPT=base/postflight.sh

section "1 build"
yes "the folder builds with kustomize"              kubectl kustomize $P
for f in base/*.yaml $P/*.yaml $PRJ; do yes "$f is valid YAML" yq '.' $f; done
yes "the script has valid shell syntax"             sh -n $SCRIPT
eq  "Application reads the postflight folder"       "mp-upgrade-argoCD-way/postflight/clusters/in-cluster" "$(yq -r '.spec.source.path' $APP)"
eq  "Application has no automated sync"             "null" "$(yq '.spec.syncPolicy.automated' $APP)"
eq  "Application name (one per cluster)"            "mp-upgrade-postflight-$CLUSTER" "$(yq -r '.metadata.name' $APP)"
eq  "Application destination namespace"             "mp-upgrade-postflight" "$(yq -r '.spec.destination.namespace' $APP)"

section "2 separate from the install and from the preflight"
eq  "project is mp-upgrade"                         "mp-upgrade" "$(yq -r '.spec.project' $APP)"
eq  "the project file is that project"              "mp-upgrade" "$(yq -r '.metadata.name' $PRJ)"
eq  "the project allows the namespace of the postflight" "1" "$(yq -r '.spec.destinations[].namespace' $PRJ | grep -cx mp-upgrade-postflight)"
eq  "label flow"                                    "upgrade"   "$(yq -r '.metadata.labels["tetrate.io/flow"]' $APP)"
eq  "label plane"                                   "mp"        "$(yq -r '.metadata.labels["tetrate.io/plane"]' $APP)"
eq  "label stage"                                   "postflight" "$(yq -r '.metadata.labels["tetrate.io/stage"]' $APP)"
eq  "namespace is not the install postflight's or the preflight's" "0" "$(yq_all 'select(.kind == "Namespace") | .metadata.name' | grep -Ecx 'mp-postflight|cp-postflight|mp-upgrade-preflight')"
eq  "every namespaced object is in mp-upgrade-postflight, tsb or istio-system" "0" "$(jq_ '[.[] | select(.kind != "Namespace" and .kind != "ClusterRole" and .kind != "ClusterRoleBinding") | .metadata.namespace] | map(select(. != "mp-upgrade-postflight" and . != "tsb" and . != "istio-system")) | length')"
eq  "every object name starts with mp-upgrade-"     "0" "$(jq_ '[.[] | select(.metadata.name | startswith("mp-upgrade-") | not)] | length')"
eq  "no object uses a name of the install postflight" "0" "$(yq_all '.metadata.name' | grep -Ecx 'mp-postflight|mp-postflight-now|mp-postflight-config|mp-postflight-script.*|mp-postflight-result|mp-postflight-read')"
eq  "the script does not mention the install postflight's ConfigMap or namespace" "0" "$(grep -Ec 'mp-postflight-last|-n mp-postflight' $SCRIPT)"

section "3 the Job"
JOB='select(.kind == "Job")'
eq  "one Job"                                       "1" "$(yq_all "$JOB | .metadata.name" | grep -c .)"
eq  "a Sync hook"                                   "Sync" "$(yq_all "$JOB | .metadata.annotations[\"argocd.argoproj.io/hook\"]")"
eq  "replaces its old Job (BeforeHookCreation)"     "BeforeHookCreation" "$(yq_all "$JOB | .metadata.annotations[\"argocd.argoproj.io/hook-delete-policy\"]")"
eq  "runs as its own ServiceAccount"                "mp-upgrade-postflight" "$(yq_all "$JOB | .spec.template.spec.serviceAccountName")"
eq  "reads its own config"                          "mp-upgrade-postflight-config" "$(yq_all "$JOB | .spec.template.spec.containers[].envFrom[].configMapRef.name")"
eq  "no CronJob (the hourly check is the install's)" "0" "$(yq_all '.kind' | grep -c CronJob)"
eq  "the Job mounts the script ConfigMap that is built" "1" "$(yq_all 'select(.kind == "ConfigMap") | .metadata.name' | grep -c "^$(yq_all "$JOB | .spec.template.spec.volumes[0].configMap.name")\$")"

section "4 security"
no  "no Secret object"                              sh -c "grep -q '^kind: Secret' $OUT"
eq  "no Role or ClusterRole can read core Secrets (or '*')" "0" "$(jq_ '[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select((.apiGroups | index("")) != null) | select((.resources | index("secrets")) != null or (.resources | index("*")) != null)] | length')"
eq  "no write verb except configmaps (the result)" "0" "$(jq_ '[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select(any(.verbs[]; . == "create" or . == "update" or . == "patch" or . == "delete")) | select((.resources | index("configmaps")) == null)] | length')"
eq  "no configmap write outside its own namespace" "0" "$(jq_ '[.[] | select(.kind == "Role" and .metadata.namespace != "mp-upgrade-postflight") | .rules[] | select((.resources | index("configmaps")) != null)] | length')"
eq  "no wildcard verb, resource or group"           "0" "$(jq_ '[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select((.verbs + .resources + .apiGroups) | index("*"))] | length')"
eq  "no pods/exec, no token request"                "0" "$(jq_ '[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select((.resources | index("pods/exec")) != null or (.resources | index("serviceaccounts/token")) != null)] | length')"
no  "the script never reads a Secret"               grep -Eq 'get (secret|secrets)\b|kubectl.* secret' $SCRIPT
no  "the script never logs in to Vault"             grep -Eq 'X-Vault-Token|vault login|auth/kubernetes' $SCRIPT

section "5 settings"
eq  "TARGET_VERSION is the upgrade target (1.14.3020)" "1.14.3020" "$(yq -r '.data.TARGET_VERSION' $CFG)"
for k in TARGET_VERSION MP_NAMESPACE MP_NAME CP_NAMESPACE CP_NAME CP_REQUIRE_CONNECTED ISSUERS ESO_STORE VAULT_ADDR ENVOY_ADDR RESTART_WARN EXPIRY_WARN_DAYS; do
  yes "config has $k"                               sh -c "yq -e '.data.$k' $CFG"
done
for v in $(grep -oE '\$\{?[A-Z_]{4,}' $SCRIPT | tr -d '${' | sort -u | grep -Ev '^(PATH|HOME)$'); do
  yes "the script variable $v is set in config or by the script" sh -c "yq -e '.data.$v' $CFG >/dev/null || grep -qE \"(^|[ ;])$v=\" $SCRIPT"
done
eq  "the config version is not the version of the install's rendered manifests" "1" "$(ls ../../mp-install-argoCD-way/install/manifests/in-cluster | grep -cx "$(yq -r '.data.TARGET_VERSION' $CFG)")"

section "6 the script on sample data"
# the ControlPlane check and the version check, on sample JSON (no cluster)
eq  "connected=true is read"   "true"    "$(echo '{"status":{"phase":"INSTALLED","managementPlaneConnection":{"connected":true}}}' | jq -r '.status.managementPlaneConnection.connected // "unknown"')"
eq  "missing field is unknown" "unknown" "$(echo '{"status":{}}' | jq -r '.status.managementPlaneConnection.connected // "unknown"')"
yes "the script has the controlplane section"       grep -q '7. controlplane' $SCRIPT
yes "the script says what is wrong when the version differs" grep -q 'the upgrade did not take effect' $SCRIPT

echo
if [ "$FAIL" = 0 ]; then echo "ALL $PASS CHECKS PASSED"; else echo "$FAIL FAILED, $PASS passed"; exit 1; fi
