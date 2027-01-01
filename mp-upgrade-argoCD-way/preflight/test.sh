#!/usr/bin/env bash
# Offline checks of the MP upgrade checks (base/ and clusters/<cluster>/). Needs kubectl, yq, jq. No cluster.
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
OUT=$(mktemp); kubectl kustomize $P > "$OUT" 2>/dev/null
STEPS="cluster-health version-skew image-check backup-postgres backup-k8s-objects route-baseline"
yq_all() { yq -N "$1" "$OUT"; }
J=$(mktemp); yq -N -o=json -I=0 '.' "$OUT" | jq -s '.' > "$J"
jq_() { jq -r "$1" "$J"; }

section "1 build"
yes "the folder builds with kustomize"              kubectl kustomize $P
for f in base/*.yaml $P/*.yaml; do yes "$f is valid YAML" yq '.' $f; done
APP=$P/application.yaml
eq  "Application reads the preflight folder"        "mp-upgrade-argoCD-way/preflight/clusters/in-cluster" "$(yq -r '.spec.source.path' $APP)"
eq  "Application has no automated sync"             "null" "$(yq '.spec.syncPolicy.automated' $APP)"
eq  "Application is in its own project"           "mp-upgrade" "$(yq -r '.spec.project' $APP)"
eq  "label flow"                                    "upgrade"   "$(yq -r '.metadata.labels["tetrate.io/flow"]' $APP)"
eq  "label plane"                                   "mp"        "$(yq -r '.metadata.labels["tetrate.io/plane"]' $APP)"
eq  "label stage"                                   "preflight" "$(yq -r '.metadata.labels["tetrate.io/stage"]' $APP)"
eq  "Application name (one per cluster)"           "mp-upgrade-preflight-$CLUSTER" "$(yq -r '.metadata.name' $APP)"

section "1b project"
PRJ=../appproject.yaml
eq  "the project name is the project of the Application" "$(yq -r '.spec.project' $APP)" "$(yq -r '.metadata.name' $PRJ)"
eq  "the project is not one of the install projects" "0" "$(yq -r '.metadata.name' $PRJ | grep -Ecx 'tsb|mp-install-prereqs|cp-install|default')"
eq  "the project allows only the repo of this Application" "$(yq -r '.spec.source.repoURL' $APP)" "$(yq -r '.spec.sourceRepos | join(" ")' $PRJ)"
eq  "the project does not allow Secrets"            "0" "$(yq -r '(.spec.namespaceResourceWhitelist + .spec.clusterResourceWhitelist)[] | .kind' $PRJ | grep -Ecx 'Secret|\*')"
eq  "the project allows no Tetrate, Istio, ESO or cert-manager kinds" "0" "$(yq -r '(.spec.namespaceResourceWhitelist + .spec.clusterResourceWhitelist)[] | .group' $PRJ | grep -Ec 'tetrate|istio|external-secrets|cert-manager')"
eq  "the project destinations are the namespaces of the objects" "datastores image-sync istio-system mp-upgrade-postflight mp-upgrade-preflight tsb" "$(yq -r '.spec.destinations[].namespace' $PRJ | sort -u | tr '\n' ' ' | sed 's/ $//')"

section "2 steps and order"
exp=1
for s in $STEPS; do
  eq "$s: Sync hook"                               "Sync" "$(yq_all "select(.kind == \"Job\" and .metadata.name == \"$s\") | .metadata.annotations[\"argocd.argoproj.io/hook\"]")"
  eq "$s: sync wave $exp"                          "$exp" "$(yq_all "select(.kind == \"Job\" and .metadata.name == \"$s\") | .metadata.annotations[\"argocd.argoproj.io/sync-wave\"]")"
  eq "$s: replaces its old Job (BeforeHookCreation)" "BeforeHookCreation" "$(yq_all "select(.kind == \"Job\" and .metadata.name == \"$s\") | .metadata.annotations[\"argocd.argoproj.io/hook-delete-policy\"]")"
  eq "$s: runs as its own ServiceAccount"          "mp-upgrade-$s" "$(yq_all "select(.kind == \"Job\" and .metadata.name == \"$s\") | .spec.template.spec.serviceAccountName")"
  eq "$s: reads the run trigger and its own config" "mp-upgrade-run $( [ $s = image-check ] && echo 'version-skew-config ')$s-config" "$(yq_all "select(.kind == \"Job\" and .metadata.name == \"$s\") | .spec.template.spec.containers[] | select(.envFrom) | .envFrom[].configMapRef.name" | grep -vx -e 'supported-paths' | tr '\n' ' ' | sed 's/ $//')"
  yes "$s: the script has valid shell syntax"      sh -c "yq -N 'select(.kind == \"Job\" and .metadata.name == \"$s\") | .spec.template.spec.containers[] | select(.args) | .args[0]' $OUT | sh -n"
  exp=$((exp+1))
done

section "2b the volume is not waited for before its first Job"
eq  "the volume is in the wave of the first Job that mounts it (a Pending volume is Progressing, and it binds only when a pod mounts it)" "$(yq_all 'select(.kind == "Job") | select(.spec.template.spec.volumes[].persistentVolumeClaim.claimName == "mp-upgrade-backups") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' | grep -v '^---$' | sort -n | head -1)" "$(yq_all 'select(.kind == "PersistentVolumeClaim") | .metadata.annotations["argocd.argoproj.io/sync-wave"]')"

section "2c every ConfigMap a Job refers to exists, with the key"
# Jobs name ConfigMaps in envFrom, in env (configMapKeyRef), and as volumes. A name left over from the old per-step configs fails here, not in the cluster.
have=$(yq_all 'select(.kind == "ConfigMap") | .metadata.name' | grep -v '^---$' | sort -u)
refs=$(jq_ '[.[] | select(.kind == "Job") | .spec.template.spec | ((.containers + (.initContainers // []))[] | ((.envFrom // [])[] | .configMapRef.name), ((.env // [])[] | .valueFrom.configMapKeyRef.name // empty)), ((.volumes // [])[] | .configMap.name // empty)] | unique | .[]')
for r in $refs; do
  yes "ConfigMap $r (used by a Job) is built"       sh -c "printf '%s\n' \"\$0\" | grep -qx \"\$1\"" "$have" "$r"
done
for pair in $(jq_ '[.[] | select(.kind == "Job") | .spec.template.spec.containers[] | (.env // [])[] | select(.valueFrom.configMapKeyRef) | .valueFrom.configMapKeyRef | "\(.name)/\(.key)"] | unique | .[]'); do
  n="${pair%%/*}"; k="${pair#*/}"
  yes "ConfigMap $n has the key $k"                 sh -c "jq -e --arg n \"\$0\" --arg k \"\$1\" '.[] | select(.kind == \"ConfigMap\" and .metadata.name == \$n) | .data | has(\$k)' $J | grep -q true" "$n" "$k"
done

section "2d image-check on a stub registry"
IC=$(mktemp -d); mkdir -p $IC/bin
kubectl kustomize $P 2>/dev/null | yq -N 'select(.kind == "Job" and .metadata.name == "image-check") | .spec.template.spec.containers[0].args[0]' > $IC/ic.sh
# stub kubectl: the image lists come from $LISTFILE (when it exists), evidence writes are ignored
cat > $IC/bin/kubectl <<'STUB'
#!/bin/sh
case "$*" in
  *"get configmap image-sync-images"*) [ -s "$LISTFILE" ] && jq -n --arg l "$(cat $LISTFILE)" '{data:{"1.14.3020":$l}}' || exit 1;;
  *) exit 0;;
esac
STUB
# stub curl: the registry answers 200 for every image except those in $ABSENT
cat > $IC/bin/curl <<'STUB'
#!/bin/sh
case "$*" in
  *"/v2/ "*|*"/v2/") [ -n "$REGDOWN" ] && { printf 000; exit 7; }; printf 200;;
  *) for a in $ABSENT; do case "$*" in *"/$a"*) printf 404; exit 0;; esac; done; printf 200;;
esac
STUB
chmod +x $IC/bin/kubectl $IC/bin/curl
printf 'tsboperator-server:1.14.3020\ntsb-front-envoy:1.14.3020\nxcp:1.14.3020\n' > $IC/list
icrun() { env PATH=$IC/bin:$PATH RUN_ID=run-001 TSB_VERSION=1.14.3020 IMAGE_REGISTRY_URL=http://r:5000 IMAGE_SYNC_NAMESPACE=image-sync IMAGE_NAMES=tsboperator-server "$@" sh $IC/ic.sh 2>&1; }
o="$(LISTFILE=$IC/list icrun)"
eq  "all images present (list of image-sync): RESULT success" "1" "$(printf '%s\n' "$o" | grep -c '^RESULT: success')"
eq  "all images present: 3 images looked up"        "3" "$(printf '%s\n' "$o" | grep -c '^PASS: [a-z-]*:1.14.3020')"
o="$(LISTFILE=$IC/list ABSENT=xcp icrun)"
eq  "one image missing: RESULT failed"              "1" "$(printf '%s\n' "$o" | grep -c '^RESULT: failed')"
yes "one image missing: the FAIL names it and says what to run" sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: 1 of 3 images of 1.14.3020 are not in http://r:5000: xcp:1.14.3020.*prereqs-image-sync'" "$o"
o="$(LISTFILE=$IC/none icrun)"
eq  "no image-sync list: falls back to IMAGE_NAMES (1 image), with a WARN" "1" "$(printf '%s\n' "$o" | grep -c '^WARN: no image list')"
eq  "no image-sync list, image present: RESULT success" "1" "$(printf '%s\n' "$o" | grep -c '^RESULT: success')"
o="$(LISTFILE=$IC/none ABSENT=tsboperator-server icrun)"
eq  "no image-sync list, operator image missing: RESULT failed" "1" "$(printf '%s\n' "$o" | grep -c '^RESULT: failed')"
o="$(LISTFILE=$IC/none icrun IMAGE_NAMES=)"
yes "no list and no IMAGE_NAMES: a FAIL (nothing to check is not a pass)" sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: no image list for 1.14.3020'" "$o"
o="$(LISTFILE=$IC/list REGDOWN=1 icrun)"
yes "registry down: a FAIL that says so"            sh -c "printf '%s\n' \"\$0\" | grep -q '^FAIL: registry http://r:5000 not reachable'" "$o"

section "3 security"
KINDS=$(yq_all '[.kind] | .[0]' | grep -v '^---$' | sort -u)
for k in $(yq_all 'select(.kind != "Namespace") | .kind' | grep -v '^---$' | sort -u); do
  yes "the project allows the kind $k"             sh -c "yq -r '(.spec.namespaceResourceWhitelist + .spec.clusterResourceWhitelist)[] | .kind' $PRJ | grep -qx $k"
done
eq  "image-check reads exactly one ConfigMap in image-sync (image-sync-images), get only" "get image-sync-images" "$(jq_ '[.[] | select(.kind == "Role" and .metadata.namespace == "image-sync") | .rules[] | ((.verbs | join(",")) + " " + (.resourceNames | join(",")))] | join(";")')"
no  "no Secret object"                              sh -c "grep -q '^kind: Secret' $OUT"
eq  "no Role or ClusterRole can read core Secrets (or '*' in the core group)" "0" "$(jq_ '[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select((.apiGroups | index("")) != null) | select((.resources | index("secrets")) != null or (.resources | index("*")) != null)] | length')"
eq  "no write verb except configmaps (evidence) and pods/exec (Postgres dump)" "0" "$(jq_ '[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select(any(.verbs[]; . == "create" or . == "update" or . == "patch" or . == "delete")) | select(((.resources | index("configmaps")) == null) and ((.resources | index("pods/exec")) == null))] | length')"
eq  "only the Postgres namespace allows pods/exec"  "datastores" "$(yq_all 'select(.kind == "Role") | select(.rules[].resources[] == "pods/exec") | .metadata.namespace' | grep -v '^---$' | sort -u)"
no  "no Job reads a Secret"                         grep -Eq 'get secret|get secrets|-o jsonpath=.\{\.data' $OUT
no  "no Job asks for a Vault token or a service account token" sh -c "grep -Eq 'create token|X-Vault-Token|auth/kubernetes/login' $OUT"
eq  "SECRET_NAMESPACES is empty (no Secret metadata)" "" "$(yq_all 'select(.metadata.name == "backup-k8s-objects-config") | .data.SECRET_NAMESPACES')"
no  "no password in any config"                     sh -c "grep -Eqi 'password: |PGPASSWORD=[^\"\$]' $OUT"

section "4 names (must not collide with the old preflight steps or the MP)"
eq  "everything namespaced is in mp-upgrade-preflight, tsb, istio-system, datastores or image-sync" "datastores image-sync istio-system mp-upgrade-preflight tsb" "$(yq_all 'select(.kind != "Namespace" and .metadata.namespace != null) | .metadata.namespace' | grep -v '^---$' | sort -u | tr '\n' ' ' | sed 's/ $//')"
no  "no object in the namespace preflight"          sh -c "yq -N '.metadata.namespace' $OUT | grep -qx preflight"
eq  "every Role, RoleBinding and ClusterRole name starts with mp-upgrade-" "0" "$(yq_all 'select(.kind == "Role" or .kind == "RoleBinding" or .kind == "ClusterRole" or .kind == "ClusterRoleBinding") | .metadata.name' | grep -v '^---$' | grep -vc '^mp-upgrade-' | tr -d ' ')"
eq  "the backup volume is never pruned or deleted"  "Prune=false,Delete=false" "$(yq_all 'select(.kind == "PersistentVolumeClaim") | .metadata.annotations["argocd.argoproj.io/sync-options"]')"
eq  "the Jobs mount the volume mp-upgrade-backups"  "mp-upgrade-backups" "$(yq_all 'select(.kind == "Job" and .metadata.name == "backup-postgres") | .spec.template.spec.volumes[] | select(.persistentVolumeClaim) | .persistentVolumeClaim.claimName')"
eq  "the evidence ConfigMap is mp-upgrade-<RUN_ID>" "6" "$(yq_all 'select(.kind == "Job") | .spec.template.spec.containers[].args[0]' | grep -c 'CM="mp-upgrade-\${RUN_ID}"')"

section "5 settings"
for c in cluster-health-config version-skew-config backup-postgres-config backup-k8s-objects-config route-baseline-config; do
  eq "$c: CLUSTER_NAME is the cluster folder" "$CLUSTER" "$(yq_all "select(.metadata.name == \"$c\") | .data.CLUSTER_NAME")"
done
RUN=$(yq_all 'select(.metadata.name == "mp-upgrade-run") | .data.RUN_ID')
yes "RUN_ID is lower-case letters, digits and '-'"  sh -c "echo '$RUN' | grep -Eqx '[a-z0-9-]+'"
VS=$(yq_all 'select(.metadata.name == "version-skew-config")')
TO=$(echo "$VS" | yq -r '.data.TSB_VERSION'); NOW=$(echo "$VS" | yq -r '.data.MP_VERSION')
yes "TSB_VERSION is a version rendered for the MP"  sh -c "yq -r '.versions[]' ../../mp-install-argoCD-way/install/versions.yaml | grep -qx '$TO'"
yes "MP_VERSION is a version rendered for the MP"   sh -c "yq -r '.versions[]' ../../mp-install-argoCD-way/install/versions.yaml | grep -qx '$NOW'"
eq  "CP_VERSIONS names this cluster"                "in-cluster" "$(echo "$VS" | yq -r '.data.CP_VERSIONS' | tr ' ' '\n' | cut -d= -f1 | grep -x in-cluster)"
eq  "the Postgres namespace is the same in the health check and the dump" "$(yq_all 'select(.metadata.name == "backup-postgres-config") | .data.POSTGRES_NAMESPACE')" "$(yq_all 'select(.metadata.name == "cluster-health-config") | .data.POSTGRES_NAMESPACE')"
eq  "BACKUP_LIMIT_MB equals the volume size (Mi)"   "250" "$(yq_all 'select(.metadata.name == "backup-postgres-config") | .data.BACKUP_LIMIT_MB')"
eq  "the volume size"                               "250Mi" "$(yq_all 'select(.kind == "PersistentVolumeClaim") | .spec.resources.requests.storage')"

/bin/rm -f "$OUT" "$J"
section "6 cluster-health with OAP scaled to 0"
CH=$(mktemp -d)
kubectl kustomize $P 2>/dev/null | yq -N 'select(.kind == "Job" and .metadata.name == "cluster-health") | .spec.template.spec.containers[0].args[0]' > $CH/ch.sh
awk '/^ *check_cp_connections\(\) \{/{f=1} f{print} f&&/^ *}$/{exit}' $CH/ch.sh > $CH/fn.sh
yes "check_cp_connections is found in the script"   test -s $CH/fn.sh
cat > $CH/cp.json <<'JSON'
{"items":[{"status":{"components":{"oap":{"connected":false,"errorMessage":"No replicas configured for deployment oap-deployment","status":"FAILED"},"xcp":{"edge":{"connected":true}}},
"managementPlaneConnection":{"connected":false},"telemetryStoreConnection":{"connected":false},"phase":"FAILED"}}]}
JSON
sed 's/"edge":{"connected":true/"edge":{"connected":false/' $CH/cp.json > $CH/cp-edge.json
chrun() { { echo 'pass() { echo "PASS: $1"; }; warn() { echo "WARN: $1"; }; fail() { echo "FAIL: $1"; }; istrue() { [ "${1:-}" = "true" ]; }'; echo "D=$CH"; cat $CH/fn.sh; echo check_cp_connections; } > $CH/run.sh; cp $CH/$1 $CH/cr-controlplanes.json; env ALLOW_SCALED_DOWN=$2 CP_REQUIRE_MP_CONNECTION=true sh $CH/run.sh; }
eq  "OAP at 0, ALLOW_SCALED_DOWN=true: no FAIL"     "0" "$(chrun cp.json true | grep -c '^FAIL')"
eq  "OAP at 0, ALLOW_SCALED_DOWN=true: both connections are WARN" "2" "$(chrun cp.json true | grep -c '^WARN')"
eq  "ALLOW_SCALED_DOWN=false: both connections FAIL" "2" "$(chrun cp.json false | grep -c '^FAIL')"
eq  "XCP edge down: FAIL even with OAP at 0"        "3" "$(chrun cp-edge.json true | grep -c '^FAIL')"

echo
if [ "$FAIL" = 0 ]; then echo "ALL $PASS CHECKS PASSED"; exit 0; fi
echo "$FAIL FAILED, $PASS passed"; exit 1
