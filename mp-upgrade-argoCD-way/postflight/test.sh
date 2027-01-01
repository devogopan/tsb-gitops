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
eq  "TARGET_VERSION is the one version of the upgrade (upgrade/versions.yaml)" "$(yq -r '.versions[0]' ../upgrade/versions.yaml)" "$(yq -r '.data.TARGET_VERSION' $CFG)"

section "6 the script on sample data"
# the ControlPlane check and the version check, on sample JSON (no cluster)
eq  "connected=true is read"   "true"    "$(echo '{"status":{"phase":"INSTALLED","managementPlaneConnection":{"connected":true}}}' | jq -r '.status.managementPlaneConnection.connected // "unknown"')"
eq  "missing field is unknown" "unknown" "$(echo '{"status":{}}' | jq -r '.status.managementPlaneConnection.connected // "unknown"')"
yes "the script has the controlplane section"       grep -q '7. controlplane' $SCRIPT
yes "the script says what is wrong when the version differs" grep -q 'the upgrade did not take effect' $SCRIPT

# OAP scaled to 0: the scripts run against a stub kubectl that returns the status of a real CP (phase FAILED, oap "No replicas configured", both OAP connections false, XCP edge connected)
OAPDIR=$(mktemp -d); mkdir -p $OAPDIR/bin
cat > $OAPDIR/cp.json <<'JSON'
{"status":{"components":{"collector":{"connected":true,"status":"INSTALLED"},"istio":{"istiod":[{"status":"INSTALLED"}]},
"oap":{"connected":false,"errorMessage":"No replicas configured for deployment oap-deployment","status":"FAILED"},
"onboarding":{"operator":{"status":"INSTALLED","version":"1.14.3005"}},"wasmFetcher":{"status":"INSTALLED","version":"1.14.3005"},
"xcp":{"edge":{"connected":true,"status":"INSTALLED"},"operator":{"status":"INSTALLED"}}},
"managementPlaneConnection":{"connected":false,"errorMessage":"failed to fetch connection status for oap"},"phase":"FAILED","telemetryStoreConnection":{"connected":false}}}
JSON
sed 's/"edge":{"connected":true/"edge":{"connected":false/' $OAPDIR/cp.json > $OAPDIR/cp-edge.json
sed 's/"wasmFetcher":{"status":"INSTALLED"/"wasmFetcher":{"status":"FAILED"/' $OAPDIR/cp.json > $OAPDIR/cp-wasm.json
echo '{"status":{"phase":"FAILED","tsbVersion":"v1.14.3005","components":{"oap":{"status":"FAILED"},"apiServer":{"status":"INSTALLED"}}}}' > $OAPDIR/mp.json
sed 's/"apiServer":{"status":"INSTALLED"/"apiServer":{"status":"FAILED"/' $OAPDIR/mp.json > $OAPDIR/mp-api.json
cat > $OAPDIR/bin/kubectl <<STUB
#!/bin/sh
case "\$*" in
  *"get deploy oap-deployment"*|*"get deploy oap "*) echo "\${OAP_REPLICAS:-0}";;
  *"get controlplane"*) cat $OAPDIR/\${CPFILE:-cp.json};;
  *"get managementplane"*) cat $OAPDIR/\${MPFILE:-mp.json};;
  *"get deploy -o json"*) echo '{"items":[{"metadata":{"name":"a"},"spec":{"replicas":1},"status":{"readyReplicas":1}},{"metadata":{"name":"oap"},"spec":{"replicas":0}}]}';;
  *"get pods"*) echo '{"items":[]}';;
  *"get externalsecret"*) echo '{"items":[{"metadata":{"name":"x"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}';;
  *"get certificate"*) echo '{"items":[{"metadata":{"name":"c"},"status":{"conditions":[{"type":"Ready","status":"True"}],"notAfter":"2099-01-01T00:00:00Z"}}]}';;
  *"get clusterissuer"*|*"get clustersecretstore"*) echo True;;
  *) exit 0;;
esac
STUB
printf '#!/bin/sh\ncase "$*" in *"-w"*) printf 200;; *) echo;; esac\n' > $OAPDIR/bin/curl
chmod +x $OAPDIR/bin/kubectl $OAPDIR/bin/curl
oaprun() { env PATH=$OAPDIR/bin:$PATH NS=tsb MP_NAMESPACE=tsb MP_NAME=managementplane OAP_DEPLOYMENT=oap CP_NAMESPACE=istio-system CP_NAME=controlplane CP_OAP_DEPLOYMENT=oap-deployment EXPECTED_VERSION=1.14.3005 TARGET_VERSION=1.14.3005 RESTART_WARN=5 EXPIRY_WARN_DAYS=15 ISSUERS=x ESO_STORE=x VAULT_ADDR=http://v ENVOY_ADDR=e:1 CP_REQUIRE_CONNECTED=true "$@" sh $SCRIPT 2>&1; }

section "7 OAP scaled to 0"
o="$(oaprun)"
eq  "OAP at 0: no FAIL about the MP or the CP"      "0" "$(printf '%s\n' "$o" | grep -Ec '^FAIL: (managementplane|controlplane)')"
yes "OAP at 0: the MP phase is a WARN that says why" sh -c "printf '%s\n' \"\$0\" | grep -q '^WARN: managementplane: phase is FAILED, only because OAP'" "$o"
yes "OAP at 0: the XCP edge is a PASS"              sh -c "printf '%s\n' \"\$0\" | grep -q '^PASS: controlplane: the XCP edge'" "$o"
yes "OAP at 0: the lost MP connection is a WARN"    sh -c "printf '%s\n' \"\$0\" | grep -q '^WARN: controlplane: managementPlaneConnection is false'" "$o"
o="$(OAP_REPLICAS=1 oaprun)"
yes "OAP at 1: the lost MP connection is a FAIL"    sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: controlplane: managementPlaneConnection is false'" "$o"
o="$(CPFILE=cp-edge.json oaprun)"
yes "OAP at 0, XCP edge down: a FAIL"               sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: controlplane: the XCP edge'" "$o"

section "8 a cluster installed by hand (no cert-manager, no ESO, no Vault)"
# the stub kubectl knows no Certificates and no ExternalSecrets, and Vault and the issuers answer nothing
cat > $OAPDIR/bin/kubectl <<STUB
#!/bin/sh
case "\$*" in
  *"get deploy oap-deployment"*|*"get deploy oap "*) echo "\${OAP_REPLICAS:-1}";;
  *"get controlplane"*) cat $OAPDIR/\${CPFILE:-cp.json};;
  *"get managementplane"*) echo '{"status":{"phase":"INSTALLED","tsbVersion":"v1.14.3020","components":{"apiServer":{"status":"INSTALLED"}}}}';;
  *"get deploy -o json"*) echo '{"items":[{"metadata":{"name":"a"},"spec":{"replicas":1},"status":{"readyReplicas":1}}]}';;
  *"get pods"*) echo '{"items":[]}';;
  *) exit 1;;
esac
STUB
printf '#!/bin/sh\ncase "$*" in *"-w"*) for a in $ABSENT; do case "$*" in *"$a"*) printf 404; exit 0;; esac; done; printf 200;; *) echo;; esac\n' > $OAPDIR/bin/curl
chmod +x $OAPDIR/bin/kubectl $OAPDIR/bin/curl
sed 's/"phase":"FAILED"/"phase":"INSTALLED"/; s/"managementPlaneConnection":{"connected":false[^}]*}/"managementPlaneConnection":{"connected":true}/; s/"oap":{[^}]*}/"oap":{"connected":true,"status":"INSTALLED"}/' $OAPDIR/cp.json > $OAPDIR/cp-ok.json
handrun() { env PATH=$OAPDIR/bin:$PATH NS=tsb MP_NAMESPACE=tsb MP_NAME=managementplane TARGET_VERSION=1.14.3020 OAP_DEPLOYMENT=oap RESTART_WARN=5 EXPIRY_WARN_DAYS=15 CHECK_CERTIFICATES=false ISSUERS= ESO_STORE= VAULT_ADDR= ENVOY_ADDR= CP_NAMESPACE=istio-system CP_NAME=controlplane CP_OAP_DEPLOYMENT=oap-deployment CP_REQUIRE_CONNECTED=true "$@" sh $SCRIPT 2>&1; }
o="$(CPFILE=cp-ok.json handrun)"
eq  "all empty: no FAIL"                            "0" "$(printf '%s\n' "$o" | grep -c '^FAIL')"
eq  "all empty: RESULT pass"                        "1" "$(printf '%s\n' "$o" | grep -c '^RESULT: pass')"
eq  "all empty: five checks are SKIP, each named"   "5" "$(printf '%s\n' "$o" | grep -c '^SKIP: \(certificates\|issuers\|eso\|vault\|envoy\)')"
o="$(CPFILE=cp-ok.json handrun CHECK_CERTIFICATES=true)"
yes "CHECK_CERTIFICATES true and none found: a FAIL"  sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: certificates'" "$o"
o="$(CPFILE=cp-ok.json handrun VAULT_ADDR=http://nowhere:1 ABSENT=sys/health)"
yes "VAULT_ADDR set and Vault not answering: a FAIL" sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: vault'" "$o"
o="$(CPFILE=cp-ok.json handrun ISSUERS=vault-tsb-certs)"
yes "an issuer named and missing: a FAIL"           sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: issuer'" "$o"
o="$(CPFILE=cp-ok.json handrun ESO_STORE=vault-backend)"
yes "a store named and missing: a FAIL"             sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: eso'" "$o"
o="$(CPFILE=cp-ok.json handrun TARGET_VERSION=1.14.3005)"
yes "a hand-installed MP on another version: still a FAIL" sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: managementplane: version'" "$o"

echo
if [ "$FAIL" = 0 ]; then echo "ALL $PASS CHECKS PASSED"; else echo "$FAIL FAILED, $PASS passed"; exit 1; fi
