#!/usr/bin/env bash
# Local tests for the CP install (render pipeline, values rules, CP preflight). No cluster needed.
#
#   ./test.sh            everything (downloads the charts: needs network)
#   ./test.sh --quick    only the checks on the committed files (no network, a few seconds)
#   ./test.sh -v         also print every passing check
#
# Exit 0 = all checks passed. Run it before every push. A failed check names what is wrong.
#
#   1 inputs        versions.yaml, the environment's values (no secrets), the cp Application and its AppProject
#   2 freshness     a fresh render equals what is committed   [full only]
#   3 structure     per environment and version: the 9 objects, no Secret, operator image from the registry, CR settings, sync waves
#   4 versions      both versions render, the CRs are the same except the labels
#   5 selector      the cp Application points to a rendered version
#   6 values rules  the rules the CP operator applies to isolation boundaries, revisions, CNI and overlays
#   7 cp-preflight  the CP preflight: Job script, RBAC, ExternalSecrets, certificates at run time, Application
#   8 postflight    the hourly check of the running CP: script, CronJob, read-only RBAC, expected version
#   9 traffic test  the test backend and route from Git, and the check Job (postflight/traffic-test/)
set -uo pipefail
cd "$(dirname "$0")"

QUICK=""; VERBOSE=""
for a in "$@"; do case "$a" in --quick) QUICK=1 ;; -v) VERBOSE=1 ;; *) echo "usage: $0 [--quick] [-v]" >&2; exit 2 ;; esac; done
for t in yq helm; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done

PASS=0; FAIL=0
ok()      { PASS=$((PASS + 1)); [ -z "$VERBOSE" ] || echo "  ok   $*"; }
bad()     { FAIL=$((FAIL + 1)); echo "  FAIL $*"; }
section() { echo; echo "== $*"; }
eq()      { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected: '$2', got: '$3')"; fi; }
yes()     { if "${@:2}" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
no()      { if "${@:2}" >/dev/null 2>&1; then bad "$1"; else ok "$1"; fi; }

VERSIONS=$(yq -r '.versions[]' versions.yaml)
ENVS=$(for f in environments/*/values.yaml; do basename "$(dirname "$f")"; done)
EXPECTED_FILES="clusterrole.yaml clusterrolebinding.yaml cpcr.yaml crd.yaml deployment.yaml role.yaml rolebinding.yaml service.yaml serviceaccount.yaml"
CPAPP=argocd/cp-application.yaml
CPD=..
CPF=$CPD/preflight

# ---------------------------------------------------------------------------------------------------------------------
section "1 inputs"
echo "  environments tested: $(echo $ENVS | tr '\n' ' ')"
yes "versions.yaml parses"                          yq '.' versions.yaml
eq  "versions are unique"                           "$(echo "$VERSIONS" | wc -l | tr -d ' ')" "$(echo "$VERSIONS" | sort -u | wc -l | tr -d ' ')"
for f in $(yq -r '(.common // [])[], (.families // {})[][], (.patches // {})[][]' versions.yaml); do
  yes "customization file $f exists"                test -f "$f"
done
for e in $ENVS; do
  d=environments/$e
  eq  "$e: values.yaml is one YAML document"        "1" "$(yq 'documentIndex' $d/values.yaml | sort -u | wc -l | tr -d ' ')"
  no  "$e: values.yaml has no secrets: key"         yq -e '.secrets' $d/values.yaml
done
yes "cp Application parses"                         yq '.' $CPAPP
eq  "cp Application has no automated sync"          "null" "$(yq '.spec.syncPolicy.automated' $CPAPP)"
eq  "cp Application has no finalizer (deleting it leaves the CP running)" "null" "$(yq '.metadata.finalizers' $CPAPP)"
eq  "cp Application installs into istio-system"     "istio-system" "$(yq -r '.spec.destination.namespace' $CPAPP)"
eq  "cp Application uses the cp-install project"    "cp-install" "$(yq -r '.spec.project' $CPAPP)"
eq  "the AppProject cp-install allows only istio-system" "istio-system" "$(yq -r '.spec.destinations[].namespace' argocd/appproject.yaml | sort -u)"
eq  "the AppProject allows only the CRD and the two RBAC cluster kinds" "ClusterRole ClusterRoleBinding CustomResourceDefinition" "$(yq -r '.spec.clusterResourceWhitelist[].kind' argocd/appproject.yaml | sort | tr '\n' ' ' | sed 's/ $//')"

# ---------------------------------------------------------------------------------------------------------------------
if [ -z "$QUICK" ]; then
  section "2 freshness"
  if ./render.sh --check >/dev/null 2>&1; then ok "a fresh render equals what is committed"; else bad "render --check: the committed files are stale (run ./render.sh --all)"; fi
fi

# ---------------------------------------------------------------------------------------------------------------------
section "3 structure"
for e in $ENVS; do for v in $VERSIONS; do
  m=manifests/$e/$v; n="$e/$v"
  eq  "$n: the 9 objects"                           "$EXPECTED_FILES" "$(ls $m | tr '\n' ' ' | sed 's/ $//')"
  no  "$n: no Secret in the manifests or values"    grep -rq '^kind: Secret$' $m values/$e/$v.yaml
  eq  "$n: operator image comes from the registry of the values" "$(yq -r '.image.registry' environments/$e/values.yaml)/tsboperator-server:$v" "$(yq -r '.spec.template.spec.containers[0].image' $m/deployment.yaml)"
  eq  "$n: operator has ISTIO_ISOLATION_BOUNDARIES=true" "true" "$(yq -r '.spec.template.spec.containers[0].env[] | select(.name == "ISTIO_ISOLATION_BOUNDARIES") | .value' $m/deployment.yaml)"
  eq  "$n: CRD sync-wave -5"                        "-5" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $m/crd.yaml)"
  eq  "$n: ControlPlane CR sync-wave 10 (after the operator)" "10" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $m/cpcr.yaml)"
  eq  "$n: every namespaced object is in istio-system" "istio-system" "$(yq -r 'select(.kind != "ClusterRole" and .kind != "ClusterRoleBinding" and .kind != "CustomResourceDefinition") | .metadata.namespace' $m/*.yaml | grep -v '^---$' | sort -u)"
  eq  "$n: the CR cluster name is CLUSTER_NAME of the CP preflight" "$(yq -r '.data.CLUSTER_NAME' $CPF/config.yaml)" "$(yq -r '.spec.managementPlane.clusterName' $m/cpcr.yaml)"
  eq  "$n: the CR telemetry store is the ES of the CP preflight check" "$(yq -r '.data.ES_URL' $CPF/config.yaml | sed 's#http://##')" "$(yq -r '.spec.telemetryStore.elastic.host + ":" + (.spec.telemetryStore.elastic.port | tostring)' $m/cpcr.yaml)"
  eq  "$n: the CR has the Istio CNI and the isolation boundaries of the values" "$(yq -o=json -I=0 '[.spec.components.istio.kubeSpec.CNI, .spec.components.xcp.isolationBoundaries] | sort_keys(..)' environments/$e/values.yaml)" "$(yq -o=json -I=0 '[.spec.components.istio.kubeSpec.CNI, .spec.components.xcp.isolationBoundaries] | sort_keys(..)' $m/cpcr.yaml)"
done; done

# ---------------------------------------------------------------------------------------------------------------------
section "4 versions"
for e in $ENVS; do
  first=""
  for v in $VERSIONS; do
    c=$(yq 'del(.metadata.labels)' manifests/$e/$v/cpcr.yaml)
    if [ -z "$first" ]; then first=$c; else eq "$e: the ControlPlane CR is the same in every version (except the labels)" "$first" "$c"; fi
  done
done

# ---------------------------------------------------------------------------------------------------------------------
section "5 selector"
cpath=$(yq -r '.spec.source.path' $CPAPP)
yes "the cp Application path exists"                test -d "../../$cpath"
eq  "the cp Application version is one of the rendered versions" "1" "$(for v in $VERSIONS; do echo "cp-install-argoCD-way/install/manifests/in-cluster/$v"; done | grep -cx "$cpath")"

# ---------------------------------------------------------------------------------------------------------------------
section "6 values rules"
CPV=environments/in-cluster/values.yaml
BND='.spec.components.xcp.isolationBoundaries'
eq  "isolation boundary global has the revision default" "1" "$(yq "[$BND[] | select(.name == \"global\") | .revisions[] | select(.name == \"default\")] | length" $CPV)"
eq  "the revision default is only in global"        "1" "$(yq "[$BND[] | .revisions[] | select(.name == \"default\")] | length" $CPV)"
eq  "revision names are unique"                     "$(yq "[$BND[].revisions[].name] | length" $CPV)" "$(yq "[$BND[].revisions[].name] | unique | length" $CPV)"
eq  "revision names are valid (lowercase, digits, '-', max 56)" "0" "$(yq -r "$BND[].revisions[].name" $CPV | grep -Evc '^[a-z0-9]([-a-z0-9]{0,54}[a-z0-9])?$')"
eq  "every revision has an istio: section (required)" "0" "$(yq "[$BND[].revisions[] | select(has(\"istio\") | not)] | length" $CPV)"
eq  "the CNI revision is one of the revisions"      "1" "$(yq "[$BND[].revisions[].name | select(. == \"$(yq -r '.spec.components.istio.kubeSpec.CNI.revision' $CPV)\")] | length" $CPV)"
eq  "the operator has ISTIO_ISOLATION_BOUNDARIES=true" "true" "$(yq -r '.operator.deployment.env[] | select(.name == "ISTIO_ISOLATION_BOUNDARIES") | .value' $CPV)"
eq  "at most one overlays entry per object in the values" "0" "$(yq "[$BND[].revisions[].istio.kubeSpec.overlays // [] | group_by(.name) | .[] | select(length > 1)] | length" $CPV)"

# ---------------------------------------------------------------------------------------------------------------------
section "7 cp-preflight"
CPS=$(mktemp -d)
yes "cp-preflight kustomization renders"            sh -c "kubectl kustomize $CPF >/dev/null"
yq 'select(.kind == "Job") | .spec.template.spec.containers[0].args[0]' $CPF/job.yaml > "$CPS/job.sh"
yes "cp-preflight script has valid shell syntax"    sh -n "$CPS/job.sh"
rm -rf "$CPS"
eq  "cp-preflight Application reads the cp-install preflight folder" "cp-install-argoCD-way/preflight" "$(yq -r '.spec.source.path' $CPF/application.yaml)"
eq  "cp-preflight Application has no automated sync (it changes TSB)" "null" "$(yq '.spec.syncPolicy.automated' $CPF/application.yaml)"
eq  "the only verb on Secrets is create"            "create" "$(yq -r 'select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select(.resources[] == "secrets") | .verbs[]' $CPF/rbac.yaml | grep -v '^---$' | sort -u | tr '\n' ' ' | sed 's/ $//')"
eq  "the Secret create Role is in the CP namespace only" "istio-system" "$(yq -r 'select(.kind == "Role") | select(.rules[].resources[] == "secrets") | .metadata.namespace' $CPF/rbac.yaml | grep -v '^---$' | sort -u)"
no  "no ClusterRole in cp-preflight"                grep -q '^kind: ClusterRole' $CPF/rbac.yaml
no  "no permission to create service account tokens" grep -q 'serviceaccounts/token' $CPF/rbac.yaml
no  "the script never reads a Secret"               grep -Eq 'get secret|get secrets|-o jsonpath=.\{\.data' $CPF/job.yaml
no  "the script never asks for a token"             grep -Eq 'create token|X-Vault-Token|auth/kubernetes/login' $CPF/job.yaml
no  "the script never prints the key or the password" grep -Eq 'echo[^|;]*(\$BODY|\$OUT|privateKey|TSB_ADMIN_PASSWORD)' $CPF/job.yaml
no  "the script writes no key to a file"            grep -Eq '>[[:space:]]*"?\$D/(body|key|sa)' $CPF/job.yaml
yes "the Job deletes its ExternalSecret on exit (trap)" grep -q 'trap cleanup EXIT' $CPF/job.yaml
eq  "the admin password ExternalSecret is a Sync hook" "Sync" "$(yq -r '.metadata.annotations["argocd.argoproj.io/hook"]' $CPF/externalsecret.yaml)"
eq  "the Job may delete only its ExternalSecret"    "cp-admin-creds" "$(yq -r 'select(.kind == "Role" and .metadata.namespace == "cp-preflight") | .rules[] | select(.verbs[] == "delete") | .resourceNames[0]' $CPF/rbac.yaml | grep -v '^---$')"
eq  "elastic-credentials ExternalSecret stays (not a hook)" "none" "$(yq -r '.metadata.annotations["argocd.argoproj.io/hook"] // "none"' $CPF/elastic-credentials.yaml)"
eq  "elastic-credentials has the chart's keys"      "password username" "$(yq -r '.spec.target.template.data | keys | sort | join(" ")' $CPF/elastic-credentials.yaml)"
eq  "every namespaced object is in cp-preflight or istio-system" "cp-preflight istio-system" "$(kubectl kustomize $CPF | yq -r 'select(.kind != "Namespace") | .metadata.namespace' | grep -v '^---$' | sort -u | tr '\n' ' ' | sed 's/ $//')"
eq  "CP telemetryStore is the ES service, not the front envoy" "elasticsearch.datastores.svc.cluster.local:9200" "$(yq -r '.spec.telemetryStore.elastic.host + ":" + (.spec.telemetryStore.elastic.port | tostring)' $CPV)"
no  "CP values have no secrets: key"                yq -e '.secrets' $CPV
eq  "ES in the CP values and in the CP check are the same service" "$(yq -r '.spec.telemetryStore.elastic.host' $CPV)" "$(yq -r '.data.ES_URL' $CPF/config.yaml | sed 's#http://##; s#:9200##')"

# the public certificates of the CP are taken at run time: only fingerprint pins are in Git
no  "no certificate or key file in the CP folder"   sh -c "find $CPD -type f \\( -name '*.crt' -o -name '*.pem' -o -name '*.key' \\) | grep -q ."
no  "no private key anywhere in the CP folder"      grep -rqIE -- '-----BEGIN [A-Z ]*PRIVATE KEY-----' $CPD
no  "the CP Job mounts no certificate volume"       grep -q 'cp-preflight-certs' $CPF/job.yaml $CPF/kustomization.yaml
eq  "ES_TLS is set (true or false)"                 "ok" "$(yq -r '.data.ES_TLS' $CPF/config.yaml | grep -Eqx 'true|false' && echo ok)"
eq  "MP_CA_SHA256 holds SHA-256 fingerprints (64 hex characters each)" "0" "$(yq -r '.data.MP_CA_SHA256' $CPF/config.yaml | tr ' ' '\n' | grep -Evc '^[0-9a-fA-F]{64}$')"
eq  "ES_CA_SHA256 is empty or SHA-256 fingerprints" "0" "$(yq -r '.data.ES_CA_SHA256' $CPF/config.yaml | tr ' ' '\n' | grep -v '^$' | grep -Evc '^[0-9a-fA-F]{64}$')"
if command -v openssl >/dev/null; then
  # the helper functions of the Job (root from a chain, fingerprint pin) on a throw-away root and intermediate
  CT=$(mktemp -d)
  yq 'select(.kind == "Job") | .spec.template.spec.containers[0].args[0]' $CPF/job.yaml | sed -n '/# BEGIN cert-helpers/,/# END cert-helpers/p' | sed 's/^ *//' | grep -v '^# ' > "$CT/helpers.sh"
  (
    cd "$CT" || exit 1
    openssl req -x509 -newkey rsa:2048 -nodes -keyout r.key -out r.crt -subj "/O=T/CN=Test-Root" -days 2 >/dev/null 2>&1
    openssl req -newkey rsa:2048 -nodes -keyout y.key -out y.csr -subj "/O=T/CN=Test-Y" >/dev/null 2>&1
    printf 'basicConstraints=CA:TRUE\n' > y.ext
    openssl x509 -req -in y.csr -CA r.crt -CAkey r.key -CAcreateserial -out y.crt -days 1 -extfile y.ext >/dev/null 2>&1
    cat y.crt r.crt > chain.pem
  )
  RES=$(cd "$CT" && . ./helpers.sh && split_pem chain.pem chain && root=$(self_signed chain) && fp=$(fingerprint "$root") && { pinned "$root" "$fp" && echo pin-ok; pinned "$root" "$(printf 'ab%.0s' $(seq 32))" || echo wrong-pin-refused; pinned "$root" "x $(echo $fp | tr a-f A-F)" && echo upper-ok; [ "$(openssl x509 -in "$root" -noout -subject | sed 's/^subject= *//')" = "$(openssl x509 -in r.crt -noout -subject | sed 's/^subject= *//')" ] && echo root-is-r; split_pem y.crt only; self_signed only || echo no-root-found; } | tr '\n' ' ')
  eq  "Job helpers: the root is picked from a chain, the pin is checked (also upper case), a chain without a root is refused" "pin-ok wrong-pin-refused upper-ok root-is-r no-root-found " "$RES"
  rm -rf "$CT"
fi

# ---------------------------------------------------------------------------------------------------------------------
section "8 postflight"
PF=../postflight
cpath="$(yq -r '.spec.source.path' $CPAPP)"; cver="${cpath##*/}"
yes "postflight script has valid shell syntax"      sh -n $PF/postflight.sh
if command -v kubectl >/dev/null; then yes "postflight kustomization renders" sh -c "kubectl kustomize $PF >/dev/null"; fi
eq  "postflight version is the version the cp Application installs" "$cver" "$(yq -r '.data.EXPECTED_VERSION' $PF/config.yaml)"
eq  "CronJob runs every hour"                       "0 * * * *" "$(yq -r '.spec.schedule' $PF/cronjob.yaml)"
eq  "CronJob does not overlap itself"               "Forbid" "$(yq -r '.spec.concurrencyPolicy' $PF/cronjob.yaml)"
eq  "CronJob is not suspended in Git"               "null" "$(yq '.spec.suspend' $PF/cronjob.yaml)"
eq  "CronJob and the sync Job use the same script"  "cp-postflight-script" "$(yq -r '.spec.jobTemplate.spec.template.spec.volumes[0].configMap.name' $PF/cronjob.yaml)"
eq  "the sync Job uses the same script"             "cp-postflight-script" "$(yq -r '.spec.template.spec.volumes[0].configMap.name' $PF/job.yaml)"
eq  "the sync Job is a Sync hook (runs at every sync)" "Sync" "$(yq -r '.metadata.annotations["argocd.argoproj.io/hook"]' $PF/job.yaml)"
eq  "postflight Application reads the CP postflight folder" "cp-install-argoCD-way/postflight" "$(yq -r '.spec.source.path' $PF/application.yaml)"
eq  "postflight Application has no automated sync (it creates TSB objects)" "null" "$(yq '.spec.syncPolicy.automated' $PF/application.yaml)"
eq  "no Role grants any verb on Secrets"            "0" "$(yq -r 'select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select(.resources[] == "secrets") | .verbs[]' $PF/rbac.yaml | grep -v '^---$' | wc -l | tr -d ' ')"
eq  "no write verb in the istio-system Role (read-only)" "0" "$(yq -r 'select(.kind == "Role" and .metadata.namespace == "istio-system") | .rules[] | .verbs[]' $PF/rbac.yaml | grep -v '^---$' | grep -Ev '^(get|list)$' | wc -l | tr -d ' ')"
eq  "OAP_DEPLOYMENT is the Deployment of the CP values overlay" "$(yq -r '.spec.components.oap.kubeSpec.overlays[0].name' $CPV)" "$(yq -r '.data.OAP_DEPLOYMENT' $PF/config.yaml)"
no  "no permission to create service account tokens" grep -q 'serviceaccounts/token' $PF/rbac.yaml
no  "the script never reads a Secret"               grep -Eq 'get secret|get secrets' $PF/postflight.sh
no  "the script never asks for a token"             grep -Eq 'create token|X-Vault-Token|auth/kubernetes/login' $PF/postflight.sh

section "9 traffic test (part of cp-postflight)"
TT=../postflight/traffic-test
yes "traffic script has valid shell syntax"         sh -n $TT/traffic.sh
if command -v kubectl >/dev/null; then yes "traffic-test kustomization renders" sh -c "kubectl kustomize $TT >/dev/null"; fi
eq  "CP GitOps component is on (the TSB objects need it)" "true" "$(yq '.spec.components.gitops.enabled' $CPV)"
eq  "Workspace selects the CP cluster"              "cluster108/app-httpbin cluster108/tier2" "$(yq -r '.spec.namespaceSelector.names | join(" ")' $TT/11-tsb-workspace.yaml)"
eq  "Group selects the CP cluster"                  "cluster108/app-httpbin cluster108/tier2" "$(yq -r '.spec.namespaceSelector.names | join(" ")' $TT/12-tsb-gatewaygroup.yaml)"
eq  "the selected cluster is the CLUSTER_NAME of the preflight" "$(yq -r '.data.CLUSTER_NAME' $CPF/config.yaml)" "$(yq -r '.spec.namespaceSelector.names[0]' $TT/11-tsb-workspace.yaml | cut -d/ -f1)"
yes "cp-postflight includes the traffic test"       grep -qx '  - traffic-test' $PF/kustomization.yaml
eq  "the check Job is a Sync hook of wave 1"        "1" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $PF/job.yaml)"
eq  "every test object has a wave after the check Job (lowest wave of the test objects)" "ok" "$(kubectl kustomize $PF | yq -r 'select(.metadata.annotations["argocd.argoproj.io/sync-wave"] != null) | select(.kind != "Job") | select(.metadata.namespace != "cp-postflight") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' | grep -v '^---$' | sort -n | head -1 | awk '{print ($1 > 1) ? "ok" : "early"}')"
eq  "the sync Job tells the script it is a sync"    "sync" "$(yq -r '.spec.template.spec.containers[0].env[] | select(.name == "RUN_MODE") | .value' $PF/job.yaml)"
eq  "CONTINUE_ON_FAIL is true or false"             "ok" "$(yq -r '.data.CONTINUE_ON_FAIL' $PF/config.yaml | grep -Eqx 'true|false' && echo ok)"
eq  "the check Job is a PostSync hook"              "PostSync" "$(yq -r '.metadata.annotations["argocd.argoproj.io/hook"]' $TT/check-job.yaml)"
no  "no Secret object in the traffic test"          sh -c "kubectl kustomize $TT | grep -q '^kind: Secret'"
no  "no Role grants any verb on Secrets"            sh -c "yq -r 'select(.kind == \"Role\") | .rules[] | .resources[]' $TT/check-rbac.yaml | grep -qx secrets"
eq  "no write verb outside the result ConfigMap"    "0" "$(yq -r 'select(.kind == "Role" and .metadata.name == "cp-traffic-read") | .rules[] | .verbs[]' $TT/check-rbac.yaml | grep -v '^---$' | grep -Ev '^(get|list)$' | wc -l | tr -d ' ')"
no  "the script never reads a Secret"               grep -Eq 'get secret|get secrets' $TT/traffic.sh
yes "the script sends the request with --connect-to" grep -q -- '--connect-to' $TT/traffic.sh
eq  "TEST_HOST is the host of the Gateway"          "$(yq -r '.data.TEST_HOST' $TT/check-config.yaml)" "$(yq -r 'select(.kind == "Gateway") | .spec.servers[0].hosts[0]' $TT/13-istio-gateway.yaml | grep -v "^---$" | cut -d/ -f2)"

# ---------------------------------------------------------------------------------------------------------------------
section "9 labels (filter: argocd app list -l tetrate.io/flow=install)"
for f in ../preflight/application.yaml argocd/cp-application.yaml ../postflight/application.yaml; do
  [ -f "$f" ] || { bad "$f: Application file not found"; continue; }
  n=$(yq -r 'select(.kind == "Application") | .metadata.name' "$f")
  eq  "$n: label flow"   "install" "$(yq -r '.metadata.labels["tetrate.io/flow"]' "$f")"
  yes "$n: label plane is cp"  sh -c "yq -r '.metadata.labels[\"tetrate.io/plane\"]' $f | grep -Eqx 'cp'"
  yes "$n: label stage is preflight, install or postflight" sh -c "yq -r '.metadata.labels[\"tetrate.io/stage\"]' $f | grep -Eqx 'preflight|install|postflight'"
done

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
oaprun() { env PATH=$OAPDIR/bin:$PATH NS=istio-system CP_NAMESPACE=istio-system CP_NAME=controlplane OAP_DEPLOYMENT=oap-deployment EXPECTED_VERSION=1.14.3005 TARGET_VERSION=1.14.3005 RESTART_WARN=5 EXPIRY_WARN_DAYS=15 ISSUERS=x ESO_STORE=x VAULT_ADDR=http://v ENVOY_ADDR=e:1 CP_REQUIRE_CONNECTED=true "$@" sh $PF/postflight.sh 2>&1; }

section "10 OAP scaled to 0"
o="$(oaprun)"
eq  "OAP at 0: no FAIL"                             "0" "$(printf '%s\n' "$o" | grep -c '^FAIL')"
eq  "OAP at 0: RESULT is pass"                      "1" "$(printf '%s\n' "$o" | grep -c '^RESULT: pass')"
yes "OAP at 0: the phase is a WARN that says why"   sh -c "printf '%s\n' \"\$0\" | grep -q '^WARN: controlplane: phase is FAILED, only because OAP'" "$o"
yes "OAP at 0: the lost MP connection is a WARN that names the edge" sh -c "printf '%s\n' \"\$0\" | grep -q '^WARN: connection: managementPlaneConnection is false.*XCP edge is connected'" "$o"
yes "OAP at 0: the telemetry store is a WARN"       sh -c "printf '%s\n' \"\$0\" | grep -q '^WARN: connection: telemetry store'" "$o"
o="$(OAP_REPLICAS=1 oaprun)"
eq  "OAP at 1: the phase, the component and both connections FAIL" "4" "$(printf '%s\n' "$o" | grep -c '^FAIL')"
o="$(CPFILE=cp-edge.json oaprun)"
yes "OAP at 0, XCP edge down: still a FAIL"         sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: connection: the XCP edge'" "$o"
o="$(CPFILE=cp-wasm.json oaprun)"
yes "OAP at 0, another component failed: still a FAIL" sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: controlplane: components not INSTALLED: wasmFetcher'" "$o"

echo
if [ "$FAIL" = 0 ]; then echo "ALL $PASS CHECKS PASSED"; exit 0; fi
echo "$FAIL FAILED, $PASS passed"; exit 1
