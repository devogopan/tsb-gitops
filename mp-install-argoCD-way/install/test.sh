#!/usr/bin/env bash
# Local tests for the render pipeline of the MP install. No cluster needed.
#
#   ./test.sh            everything (downloads the charts: needs network; about 1 minute)
#   ./test.sh --quick    only the checks on the committed files (no network, a few seconds)
#   ./test.sh -v         also print every passing check
#
# Exit 0 = all checks passed. Run it before every push. A failed check names what is wrong.
#
#   1 inputs      versions.yaml, customization files, the environment's values, the mp Application, the root Application, the ExternalSecrets
#   1b runner     apply-customization.sh on small samples
#   2 freshness   a fresh render equals what is committed (catches "changed values, forgot to render")   [full only]
#   3 structure   per environment and version: the 6 objects, no Secret, operator image, CR settings, certIssuer, sync-wave
#   4 versions    both versions render, install and upgrade CRs are the same except the labels
#   5 selector    the mp Application points to a rendered version and its second path exists
#   6 guards      the safety stops work: a Secret in values, a stale render, a bad customization file   [full only]
set -uo pipefail
cd "$(dirname "$0")"

QUICK=""; VERBOSE=""
for a in "$@"; do case "$a" in --quick) QUICK=1 ;; -v) VERBOSE=1 ;; *) echo "usage: $0 [--quick] [-v]" >&2; exit 2 ;; esac; done
for t in yq helm python3; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done

PASS=0; FAIL=0
ok()      { PASS=$((PASS + 1)); [ -z "$VERBOSE" ] || echo "  ok   $*"; }
bad()     { FAIL=$((FAIL + 1)); echo "  FAIL $*"; }
section() { echo; echo "== $*"; }
eq()      { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected: '$2', got: '$3')"; fi; }
yes()     { if "${@:2}" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
no()      { if "${@:2}" >/dev/null 2>&1; then bad "$1"; else ok "$1"; fi; }

VERSIONS=$(yq -r '.versions[]' versions.yaml)
ENVS=$(for f in environments/*/values.yaml; do basename "$(dirname "$f")"; done)
EXPECTED_FILES="clusterrole.yaml clusterrolebinding.yaml crd.yaml deployment.yaml mpcr.yaml service.yaml serviceaccount.yaml"
MPAPP=argocd/apps/mp.yaml
ROOT=../root-application.yaml
PKI=../preflight/prereqs/pki/clusterissuers.yaml

# ---------------------------------------------------------------------------------------------------------------------
section "1 inputs"
echo "  environments tested: $(echo $ENVS | tr '\n' ' ')"
yes "versions.yaml parses"                         yq '.' versions.yaml
eq  "versions are unique"                          "$(echo "$VERSIONS" | wc -l | tr -d ' ')" "$(echo "$VERSIONS" | sort -u | wc -l | tr -d ' ')"
for f in $(yq -r '(.common // [])[], (.families // {})[][], (.patches // {})[][]' versions.yaml); do
  yes "customization file $f exists"               test -f "$f"
  case "$f" in *.yaml|*.yq) ok "customization file $f has a known type" ;; *) bad "customization file $f: unknown type (.yaml or .yq)" ;; esac
done
for f in customizations/*; do
  [ -e "$f" ] || continue
  grep -rq -- "$f" versions.yaml && ok "$f is used in versions.yaml" || bad "$f is not listed in versions.yaml (dead file)"
done
for e in $ENVS; do
  d=environments/$e
  eq  "$e: values.yaml is one YAML document"       "1" "$(yq 'documentIndex' $d/values.yaml | sort -u | wc -l | tr -d ' ')"
  no  "$e: values.yaml has no secrets: key"        yq -e '.secrets' $d/values.yaml
  eq  "$e: no deployment strategy type Recreate (the operator cannot apply it to an existing Deployment)" "0" "$(yq '[.. | select(tag == "!!map" and has("strategy")) | .strategy | select(.type == "Recreate")] | length' $d/values.yaml)"
  yes "$e: values.yaml has a spec"                 yq -e '.spec' $d/values.yaml
  yes "$e: image.registry is set"                  test -n "$(yq -r '.image.registry // ""' $d/values.yaml)"
  eq  "$e: cert-manager is external"               "EXTERNAL" "$(yq -r '.spec.components.internalCertProvider.certManager.managed' $d/values.yaml)"
  eq  "$e: tsbCerts issuer is the Vault ClusterIssuer for Y" "vault-tsb-certs" "$(yq -r '.spec.certIssuer.tsbCerts.issuer.certManagerIssuer.name' $d/values.yaml)"
  eq  "$e: clusterIntermediateCAs issuer is the Vault ClusterIssuer for X" "vault-istio-ca" "$(yq -r '.spec.certIssuer.clusterIntermediateCAs.issuer.certManagerIssuer.name' $d/values.yaml)"
  for n in vault-tsb-certs vault-istio-ca; do
    yes "$e: ClusterIssuer $n is defined in $PKI" test "$(yq -r "select(.kind == \"ClusterIssuer\" and .metadata.name == \"$n\") | .metadata.name" $PKI)" = "$n"
  done
done
yes "mp Application parses"                        yq '.' $MPAPP
eq  "mp Application is in sync-wave 4 (after the check, wave 3)" "4" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $MPAPP)"
eq  "mp Application syncs automatically, no prune" "false" "$(yq '.spec.syncPolicy.automated.prune' $MPAPP)"
eq  "mp Application has no finalizer (deleting it must leave the MP running)" "null" "$(yq '.metadata.finalizers' $MPAPP)"
yes "root Application parses"                      yq '.' $ROOT
eq  "root Application reads the preflight and the install apps" "mp-install-argoCD-way/preflight/prereqs/apps,mp-install-argoCD-way/install/argocd/apps" "$(yq -r '[.spec.sources[].path] | join(",")' $ROOT)"
eq  "root Application has no finalizer"            "null" "$(yq '.metadata.finalizers' $ROOT)"
for f in $(ls ../preflight/prereqs/apps/*.yaml argocd/apps/*.yaml); do
  yes "$f has a sync-wave"                         test -n "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"] // ""' $f)"
done
eq  "ExternalSecrets create admin, postgres and elastic credentials" "admin-credentials,postgres-credentials,elastic-credentials" "$(yq -r '[.metadata.name] | join(",")' secrets/in-cluster/externalsecrets.yaml | paste -sd, -)"
eq  "ExternalSecrets run before the operator (sync-wave -1)" "-1" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' secrets/in-cluster/externalsecrets.yaml | grep -v '^---' | sort -u)"
eq  "ExternalSecrets are in namespace tsb"       "tsb" "$(yq -r '.metadata.namespace' secrets/in-cluster/externalsecrets.yaml | grep -v '^---' | sort -u)"
no  "no Secret kind in secrets/ (only ExternalSecrets, no values in Git)" grep -rq '^kind: Secret$' secrets

# ---------------------------------------------------------------------------------------------------------------------
section "1b apply-customization.sh"
UT=$(mktemp -d); trap 'rm -rf "$UT"' EXIT
printf 'image:\n  registry: r\nspec:\n  org: a\n  list:\n    - one\n  deep:\n    keep: 1\n    over: 1\n' > "$UT/base.yaml"
printf 'spec:\n  org: b\n  list:\n    - two\n  deep:\n    over: 2\n    new: 3\n' > "$UT/ov.yaml"
cp "$UT/base.yaml" "$UT/v.yaml"; ./apply-customization.sh "$UT/ov.yaml" "$UT/v.yaml" >/dev/null
eq "overlay: scalar replaced"                      "b" "$(yq -r '.spec.org' "$UT/v.yaml")"
eq "overlay: list appended, not replaced"          "one,two" "$(yq -r '.spec.list | join(",")' "$UT/v.yaml")"
eq "overlay: maps merged key by key"               "1,2,3" "$(yq -r '[.spec.deep.keep, .spec.deep.over, .spec.deep.new] | join(",")' "$UT/v.yaml")"
cp "$UT/base.yaml" "$UT/v.yaml"; ./apply-customization.sh customizations/1.14-certissuer.yq "$UT/v.yaml" >/dev/null
eq "certissuer.yq: no certIssuer, nothing invented" "null" "$(yq '.spec.certIssuer' "$UT/v.yaml")"
printf 'spec:\n  certIssuer:\n    selfSigned: {}\n    tsbCerts: {}\n' > "$UT/ci.yaml"; ./apply-customization.sh customizations/1.14-certissuer.yq "$UT/ci.yaml" >/dev/null
eq "certissuer.yq: selfSigned moved"               "absent|{}|{}" "$(yq -r '(.spec.certIssuer.selfSigned // "absent") + "|" + (.spec.certIssuer.defaultIssuer.selfSigned | tostring) + "|" + (.spec.certIssuer.tsbCerts | tostring)' "$UT/ci.yaml")"
printf 'image:\n  registry: x\n' > "$UT/bad1.yaml"
no  "refused: top-level key other than spec"       ./apply-customization.sh "$UT/bad1.yaml" "$UT/base.yaml"
printf 'x: 1\n' > "$UT/bad.txt"
no  "refused: unknown file type"                   ./apply-customization.sh "$UT/bad.txt" "$UT/base.yaml"
printf '.secrets.x = "y"\n' > "$UT/sec.yq"; cp "$UT/base.yaml" "$UT/v.yaml"
no  "refused: a customization that adds secrets:"  ./apply-customization.sh "$UT/sec.yq" "$UT/v.yaml"

# ---------------------------------------------------------------------------------------------------------------------
if [ -z "$QUICK" ]; then
  section "2 freshness (downloads the charts)"
  if out=$(./render.sh --check 2>&1); then ok "a fresh render equals everything committed"; else bad "committed files are stale"; echo "$out" | sed 's/^/       /'; fi
fi

# ---------------------------------------------------------------------------------------------------------------------
section "3 structure"
for e in $ENVS; do
  reg=$(yq -r '.image.registry' environments/$e/values.yaml)
  for v in $VERSIONS; do
    m=manifests/$e/$v; w="$e $v"
    eq  "$w: the 6 objects, nothing else"          "$EXPECTED_FILES" "$(ls $m | tr '\n' ' ' | sed 's/ $//')"
    no  "$w: no Secret"                            grep -rq '^kind: Secret' $m
    no  "$w: no Helm hook annotation"              grep -rq 'helm.sh/hook' $m
    eq  "$w: operator image"                       "$reg/tsboperator-server:$v" "$(yq -r '.spec.template.spec.containers[0].image' $m/deployment.yaml)"
    eq  "$w: chart label"                          "managementplane-$v" "$(yq -r '.metadata.labels["helm.sh/chart"]' $m/deployment.yaml)"
    eq  "$w: CR name"                              "managementplane" "$(yq -r '.metadata.name' $m/mpcr.yaml)"
    eq  "$w: CR spec.hub"                          "$reg" "$(yq -r '.spec.hub' $m/mpcr.yaml)"
    eq  "$w: CR namespace is tsb"                  "tsb" "$(yq -r '.metadata.namespace' $m/mpcr.yaml)"
    eq  "$w: operator Deployment namespace is tsb" "tsb" "$(yq -r '.metadata.namespace' $m/deployment.yaml)"
    eq  "$w: CRD has sync-wave -5 (before everything)" "-5" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $m/crd.yaml)"
    eq  "$w: CRD is the ManagementPlane CRD"       "managementplanes.install.tetrate.io" "$(yq -r '.metadata.name' $m/crd.yaml)"
    eq  "$w: CR has sync-wave 10 (after the operator)" "10" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $m/mpcr.yaml)"
    eq  "$w: operator Deployment has no sync-wave (wave 0)" "null" "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $m/deployment.yaml)"
    eq  "$w: cert-manager is external"             "EXTERNAL" "$(yq -r '.spec.components.internalCertProvider.certManager.managed' $m/mpcr.yaml)"
    eq  "$w: tsbCerts issuer"                      "vault-tsb-certs" "$(yq -r '.spec.certIssuer.tsbCerts.issuer.certManagerIssuer.name' $m/mpcr.yaml)"
    eq  "$w: clusterIntermediateCAs issuer"        "vault-istio-ca" "$(yq -r '.spec.certIssuer.clusterIntermediateCAs.issuer.certManagerIssuer.name' $m/mpcr.yaml)"
    eq  "$w: certIssuer.selfSigned is gone (the operator moves it)" "absent" "$(yq '.spec.certIssuer.selfSigned // "absent"' $m/mpcr.yaml)"
    eq  "$w: certIssuer.defaultIssuer.selfSigned exists" '!!map' "$(yq '.spec.certIssuer.defaultIssuer.selfSigned | tag' $m/mpcr.yaml)"
    eq  "$w: Postgres address is the external one" "$(yq -r '.spec.dataStore.postgres.address' environments/$e/values.yaml)" "$(yq -r '.spec.dataStore.postgres.address' $m/mpcr.yaml)"
    eq  "$w: Elasticsearch host is the external one" "$(yq -r '.spec.telemetryStore.elastic.host' environments/$e/values.yaml)" "$(yq -r '.spec.telemetryStore.elastic.host' $m/mpcr.yaml)"
    no  "$w: generated values have no secrets"     yq -e '.secrets' values/$e/$v.yaml
  done
done

# ---------------------------------------------------------------------------------------------------------------------
section "4 versions"
for e in $ENVS; do
  imgs=$(for v in $VERSIONS; do yq -r '.spec.template.spec.containers[0].image' manifests/$e/$v/deployment.yaml; done | sort -u | wc -l | tr -d ' ')
  eq "$e: every version has its own operator image" "$(echo "$VERSIONS" | wc -l | tr -d ' ')" "$imgs"
  first=$(echo "$VERSIONS" | head -1)
  for v in $(echo "$VERSIONS" | tail -n +2); do
    eq "$e: CRD of $first and $v is the same" "$(yq '... comments = ""' manifests/$e/$first/crd.yaml)" "$(yq '... comments = ""' manifests/$e/$v/crd.yaml)"
    eq "$e: CR spec of $first and $v are the same (the upgrade changes the operator, not the settings)" \
      "$(yq '... comments = "" | .spec | sort_keys(..)' manifests/$e/$first/mpcr.yaml)" "$(yq '... comments = "" | .spec | sort_keys(..)' manifests/$e/$v/mpcr.yaml)"
  done
done

# ---------------------------------------------------------------------------------------------------------------------
section "5 selector"
mpath=$(yq -r '.spec.sources[0].path' $MPAPP)
mver=${mpath##*/}; menv=$(basename "$(dirname "$mpath")")
echo "$VERSIONS" | grep -x "$mver" >/dev/null && ok "mp Application version $mver is in versions.yaml" || bad "mp Application version $mver is not in versions.yaml"
yes "manifests for $menv $mver exist (path of the mp Application)"   test -d "manifests/$menv/$mver"
yes "values for $menv $mver exist"                                    test -f "values/$menv/$mver.yaml"
eq  "mp Application second source is the secrets of $menv"            "mp-install-argoCD-way/install/secrets/$menv" "$(yq -r '.spec.sources[1].path' $MPAPP)"
yes "secrets/$menv exists"                                            test -d "secrets/$menv"

# ---------------------------------------------------------------------------------------------------------------------
if [ -z "$QUICK" ]; then
  section "6 guards (on a temporary copy)"
  COPY=$(mktemp -d); trap 'rm -rf "$COPY" "$UT"' EXIT
  E=$(echo $ENVS | awk '{print $1}'); V=$(echo "$VERSIONS" | head -1)
  cp -R . "$COPY/r"; ( cd "$COPY/r" || exit 1
    printf '\nsecrets:\n  tsb:\n    adminPassword: x\n' >> environments/$E/values.yaml
    if ./render.sh $E $V >/dev/null 2>&1; then echo "FAIL secrets-in-values"; else echo "ok secrets-in-values"; fi
    cp "$OLDPWD/environments/$E/values.yaml" environments/$E/values.yaml
    yq -i '.spec.organization = "someone-else"' environments/$E/values.yaml
    if ./render.sh --check >/dev/null 2>&1; then echo "FAIL stale-render"; else echo "ok stale-render"; fi
    cp "$OLDPWD/environments/$E/values.yaml" environments/$E/values.yaml
    printf 'x: 1\n' > customizations/bad.txt
    yq -i '.common += ["customizations/bad.txt"]' versions.yaml
    if ./render.sh $E $V >/dev/null 2>&1; then echo "FAIL bad-customization-type"; else echo "ok bad-customization-type"; fi
    cp "$OLDPWD/versions.yaml" versions.yaml
    printf 'image:\n  registry: evil\n' > customizations/bad.yaml
    yq -i '.common += ["customizations/bad.yaml"]' versions.yaml
    if ./render.sh $E $V >/dev/null 2>&1; then echo "FAIL bad-customization-key"; else echo "ok bad-customization-key"; fi
    cp "$OLDPWD/versions.yaml" versions.yaml
  ) > "$COPY/guards.txt" 2>&1
  while IFS= read -r line; do
    case "$line" in ok\ *) ok "guard: ${line#ok }" ;; FAIL\ *) bad "guard: ${line#FAIL }" ;; esac
  done < "$COPY/guards.txt"
  [ "$(grep -c -E '^(ok|FAIL) ' "$COPY/guards.txt")" = "4" ] || bad "guards: expected 4 guard results, got $(grep -c -E '^(ok|FAIL) ' "$COPY/guards.txt"). Output: $(head -c 600 "$COPY/guards.txt")"
fi

echo
if [ "$FAIL" = 0 ]; then echo "ALL $PASS CHECKS PASSED"; exit 0; fi
echo "$FAIL FAILED, $PASS passed"; exit 1
