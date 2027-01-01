#!/usr/bin/env bash
# Offline checks of the upgrade's image-sync (base/ and clusters/<cluster>/). Needs kubectl, yq, jq. No cluster.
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
NS=mp-upgrade-image-sync
APP=$P/application.yaml
CFG=$P/config.yaml
PRJ=appproject.yaml
OUT=$(mktemp); kubectl kustomize $P > "$OUT" 2>/dev/null
yq_all() { yq -N "$1" "$OUT"; }
J=$(mktemp); yq -N -o=json -I=0 '.' "$OUT" | jq -s '.' > "$J"
jq_() { jq -r "$1" "$J"; }
JOB='select(.kind == "Job" and .metadata.name == "image-sync")'
SCRIPT=$(mktemp); yq_all "$JOB | .spec.template.spec.containers[0].args[0]" > "$SCRIPT"

section "1 build"
yes "the folder builds with kustomize"              kubectl kustomize $P
for f in base/*.yaml $P/*.yaml $PRJ; do yes "$f is valid YAML" yq '.' $f; done
yes "the script has valid shell syntax"             sh -n "$SCRIPT"
eq  "10 objects (ServiceAccount, 2 Roles, 2 RoleBindings, 2 ConfigMaps, Job, 2 ExternalSecrets)" "10" "$(jq_ 'length')"

section "2 one version, and the version of the upgrade"
eq  "the config has VERSION and no INSTALL_VERSION or UPGRADE_VERSION" "VERSION" "$(yq -r '.data | keys | map(select(test("VERSION"))) | join(" ")' $CFG)"
eq  "the script loops over VERSION only"             "1" "$(grep -c 'for V in "\$VERSION"; do' "$SCRIPT")"
no  "the script does not mention the install version settings" grep -Eq 'INSTALL_VERSION|UPGRADE_VERSION' "$SCRIPT"
eq  "VERSION is the version of upgrade/versions.yaml" "$(yq -r '.versions[0]' ../upgrade/versions.yaml)" "$(yq -r '.data.VERSION' $CFG)"

section "3 separate from the install"
eq  "every namespaced object is in $NS"              "$NS" "$(jq_ '[.[].metadata.namespace] | unique | join(" ")')"
eq  "the Application deploys to $NS"                 "$NS" "$(yq -r '.spec.destination.namespace' $APP)"
eq  "Application name (one per cluster)"             "mp-upgrade-image-sync-in-cluster" "$(yq -r '.metadata.name' $APP)"
eq  "its own project"                                "mp-upgrade-images" "$(yq -r '.spec.project' $APP)"
eq  "the project file is that project"               "mp-upgrade-images" "$(yq -r '.metadata.name' $PRJ)"
no  "not an install project"                         sh -c "yq -r '.spec.project' $APP | grep -Eqx 'tsb|mp-install-prereqs|cp-install|default|mp-upgrade|mp-upgrade-apply'"
eq  "Application reads this folder"                  "mp-upgrade-argoCD-way/image-sync/clusters/in-cluster" "$(yq -r '.spec.source.path' $APP)"
eq  "manual sync"                                    "null" "$(yq '.spec.syncPolicy.automated' $APP)"
eq  "labels flow, plane, stage"                      "upgrade mp preflight" "$(yq -r '.metadata.labels["tetrate.io/flow"] + " " + .metadata.labels["tetrate.io/plane"] + " " + .metadata.labels["tetrate.io/stage"]' $APP)"
eq  "the project allows only this namespace"         "$NS" "$(yq -r '.spec.destinations[].namespace' $PRJ | sort -u | tr '\n' ' ' | sed 's/ $//')"
eq  "the project allows only this repo"              "$(yq -r '.spec.source.repoURL' $APP)" "$(yq -r '.spec.sourceRepos | join(" ")' $PRJ)"
eq  "the install's ClusterSecretStore lets $NS use Vault" "1" "$(yq -r '.spec.conditions[0].namespaces[]' ../../mp-install-argoCD-way/preflight/prereqs/eso-store/clustersecretstore.yaml | grep -cx $NS)"
for k in $(yq_all 'select(.kind != "Namespace") | .kind' | grep -v '^---$' | sort -u); do
  yes "the project allows the kind $k"               sh -c "yq -r '(.spec.namespaceResourceWhitelist + .spec.clusterResourceWhitelist)[] | .kind' $PRJ | grep -qx $k"
done

section "4 security (no secret in Git, credentials only while the Job runs)"
no  "no Secret object"                               sh -c "grep -q '^kind: Secret' $OUT"
no  "the project allows no Secret and no wildcard"   sh -c "yq -r '(.spec.namespaceResourceWhitelist + .spec.clusterResourceWhitelist)[] | .kind' $PRJ | grep -Eqx 'Secret|\*'"
eq  "both ExternalSecrets are Sync hooks"            "Sync Sync" "$(yq_all 'select(.kind == "ExternalSecret") | .metadata.annotations["argocd.argoproj.io/hook"]' | grep -v '^---$' | tr '\n' ' ' | sed 's/ $//')"
eq  "both ExternalSecrets are replaced at every sync" "BeforeHookCreation BeforeHookCreation" "$(yq_all 'select(.kind == "ExternalSecret") | .metadata.annotations["argocd.argoproj.io/hook-delete-policy"]' | grep -v '^---$' | tr '\n' ' ' | sed 's/ $//')"
eq  "both ExternalSecrets come from the store vault-backend" "vault-backend vault-backend" "$(yq_all 'select(.kind == "ExternalSecret") | .spec.secretStoreRef.name' | grep -v '^---$' | tr '\n' ' ' | sed 's/ $//')"
eq  "the Job deletes exactly those two ExternalSecrets on exit" "1" "$(grep -c 'delete externalsecret tetrate-sync-creds tetrate-pull' "$SCRIPT")"
eq  "the Role may delete only those two ExternalSecrets" "tetrate-pull,tetrate-sync-creds" "$(jq_ '[.[] | select(.kind == "Role") | .rules[] | select(.resourceNames != null and (.verbs | index("delete"))) | select(.resources | index("externalsecrets")) | .resourceNames[]] | sort | join(",")')"
eq  "no Role can read Secrets (or '*')"              "0" "$(jq_ '[.[] | select(.kind == "Role") | .rules[] | select((.apiGroups | index("")) != null) | select((.resources | index("secrets")) != null or (.resources | index("*")) != null)] | length')"
eq  "no wildcard verb, resource or group"            "0" "$(jq_ '[.[] | select(.kind == "Role") | .rules[] | select((.verbs + .resources + .apiGroups) | index("*"))] | length')"
no  "no service account token is requested"          sh -c "grep -Eq 'create token|serviceaccounts/token' $OUT"
no  "the script never reads a Secret"                grep -Eq 'get secret|get secrets' "$SCRIPT"
eq  "the Job is a Sync hook, replaced each time"     "Sync BeforeHookCreation" "$(yq_all "$JOB | .metadata.annotations[\"argocd.argoproj.io/hook\"] + \" \" + .metadata.annotations[\"argocd.argoproj.io/hook-delete-policy\"]")"
eq  "the Job is in wave 1"                           "1" "$(yq_all "$JOB | .metadata.annotations[\"argocd.argoproj.io/sync-wave\"]")"
eq  "the ExternalSecrets are in wave 0"              "0" "$(yq_all 'select(.kind == "ExternalSecret") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' | grep -v '^---$' | sort -u)"

eq  "the reader Role for image-check: get on exactly one ConfigMap, image-sync-images" "get configmaps image-sync-images" "$(jq_ '[.[] | select(.kind == "Role" and .metadata.name == "mp-upgrade-image-check-reader") | .rules[] | ((.verbs | join(",")) + " " + (.resources | join(",")) + " " + (.resourceNames | join(",")))] | join(";")')"
eq  "the reader binding names the ServiceAccount of the preflight" "mp-upgrade-image-check mp-upgrade-preflight" "$(jq_ '.[] | select(.kind == "RoleBinding" and .metadata.name == "mp-upgrade-image-check-reader") | .subjects[0] | .name + " " + .namespace')"
eq  "the reader Role is in the image-sync namespace"  "$NS" "$(jq_ '.[] | select(.kind == "Role" and .metadata.name == "mp-upgrade-image-check-reader") | .metadata.namespace')"

section "5 settings"
for k in RUN_ID VERSION TARGET_REGISTRY TCTL_IMAGE; do yes "config has $k" sh -c "yq -e '.data.$k' $CFG"; done
eq  "the tctl template is in the namespace $NS"      "$NS" "$(grep -m1 'namespace:' base/tctl-job.tmpl | awk '{print $2}')"

echo
if [ "$FAIL" = 0 ]; then echo "ALL $PASS CHECKS PASSED"; else echo "$FAIL FAILED, $PASS passed"; exit 1; fi
