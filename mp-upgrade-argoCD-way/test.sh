#!/usr/bin/env bash
# Local tests for the whole render pipeline. No cluster needed.
#
#   ./test.sh            everything (downloads the charts: needs network; about 1-2 minutes)
#   ./test.sh --quick    only the checks on the committed files (no network, a few seconds)
#   ./test.sh -v         also print every passing check
#
# Exit 0 = all checks passed. Run it before every push and in CI. A failed check names what is wrong.
#
# What it covers
#   1 inputs        versions.yaml, every customization file, every environment's values/active file, the ApplicationSet
#   1b runner       apply-customization.sh on small samples: merge, list append, scalar replace, .yq, refusals
#   2 freshness     a fresh render equals what is committed (catches "changed values, forgot to render")      [full only]
#   3 structure     per environment and version: the 6 objects, no Secret, operator image, CR name, namespaces
#   4 content       per environment and version: the customizations changed exactly what they should (markers, certIssuer)
#                   and NOTHING else; plus per-environment golden checks
#   5 versions      what each hop changes in the CR: 1.12.8 -> 1.12.11 nothing, 1.14.3005 -> 1.14.3012 one annotation
#   6 selector      active.yaml, the hop rules, and that the ApplicationSet path exists for every version
#   7 guards        the safety stops work: a Secret in values, a stale render, a bad customization file, a wrong recorded version  [full only]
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
EXPECTED_FILES="clusterrole.yaml clusterrolebinding.yaml deployment.yaml mpcr.yaml service.yaml serviceaccount.yaml"

# normalisation for "nothing else changed": drop comments, the parts customizations may touch, empty maps/lists, sort keys
PR='del(.. | select((tag == "!!map" or tag == "!!seq") and length == 0))'
PRUNE="$PR | $PR | $PR | $PR | $PR"
TOUCHED_COMMON='del(.spec.hub) | del(.spec.components.apiServer.kubeSpec.deployment.env) | del(.spec.components.webUI.kubeSpec.deployment.podAnnotations) | del(.spec.components.frontEnvoy.kubeSpec.service.annotations)'
norm_untouched() { yq '... comments = "" | '"$TOUCHED_COMMON${2:-}"' | '"$PRUNE"' | .spec | sort_keys(..)' "$1"; }
names()  { yq -r "[$2 | .name] | join(\",\")" "$1" 2>/dev/null; }          # file, path to a list of {name:}

# ---------------------------------------------------------------------------------------------------------------------
section "1 inputs"
echo "  environments tested: $(echo $ENVS | tr '\n' ' ')(visa-* exist only on a laptop, see .gitignore)"
yes "versions.yaml parses"                         yq '.' versions.yaml
eq  "versions are unique"                          "$(echo "$VERSIONS" | wc -l | tr -d ' ')" "$(echo "$VERSIONS" | sort -u | wc -l | tr -d ' ')"
for v in $VERSIONS; do
  yes "hops: $v has an entry"                      yq -e ".hops | has(\"$v\")" versions.yaml
  for h in $(yq -r ".hops[\"$v\"][]" versions.yaml 2>/dev/null); do
    echo "$VERSIONS" | grep -x "$h" >/dev/null && ok "hops: $h (allowed before $v) is a known version" || bad "hops: $h (allowed before $v) is not in versions"
  done
done
for f in $(yq -r '(.common // [])[], (.families // {})[][], (.patches // {})[][]' versions.yaml); do
  yes "customization file $f exists"               test -f "$f"
  case "$f" in *.yaml|*.yq) ok "customization file $f has a known type" ;; *) bad "customization file $f: unknown type (.yaml or .yq)" ;; esac
done
for k in $(yq -r '(.patches // {}) | keys | .[]' versions.yaml); do
  echo "$VERSIONS" | grep -x "$k" >/dev/null && ok "patches: $k is a known version" || bad "patches: $k is not in versions"
done
for k in $(yq -r '(.families // {}) | keys | .[]' versions.yaml); do
  echo "$VERSIONS" | sed -E 's/\.[^.]+$//' | grep -x "$k" >/dev/null && ok "families: $k matches a version" || bad "families: $k matches no version"
done
for f in customizations/*; do
  grep -rq -- "$f" versions.yaml && ok "$f is used in versions.yaml" || bad "$f is not listed in versions.yaml (dead file)"
done
for e in $ENVS; do
  d=environments/$e
  eq  "$e: values.yaml is one YAML document"       "1" "$(yq 'documentIndex' $d/values.yaml | sort -u | wc -l | tr -d ' ')"
  no  "$e: values.yaml has no secrets: key"        yq -e '.secrets' $d/values.yaml
  eq  "$e: no deployment strategy type Recreate (the operator cannot apply it to an existing Deployment)" "0" "$(yq '[.. | select(tag == "!!map" and has("strategy")) | .strategy | select(.type == "Recreate")] | length' $d/values.yaml)"
  vfound=0
  for vf in $d/values-*.yaml; do
    [ -f "$vf" ] || continue
    vn=$(basename $vf .yaml); vn=${vn#values-}
    eq  "$e: variant $vn is one YAML document"          "1" "$(yq 'documentIndex' $vf | sort -u | wc -l | tr -d ' ')"
    no  "$e: variant $vn has no secrets: key"           yq -e '.secrets' $vf
    yes "$e: variant $vn has a spec and image.registry" test -n "$(yq -r '.spec.organization // ""' $vf)$(yq -r '.image.registry // ""' $vf)"
    eq  "$e: variant $vn has no strategy type Recreate" "0" "$(yq '[.. | select(tag == "!!map" and has("strategy")) | .strategy | select(.type == "Recreate")] | length' $vf)"
    cmp -s $vf $d/values.yaml && vfound=1
  done
  if ls $d/values-*.yaml >/dev/null 2>&1; then
    eq "$e: values.yaml is a copy of one variant (cp values-<variant>.yaml values.yaml; edit the variant file, not values.yaml)" "1" "$vfound"
  fi
  yes "$e: values.yaml has a spec"                 yq -e '.spec' $d/values.yaml
  yes "$e: image.registry is set"                  test -n "$(yq -r '.image.registry // ""' $d/values.yaml)"
  test ! -e $d/vars.yaml && ok "$e: no vars.yaml (not used any more)" || bad "$e: vars.yaml is left over"
  if [ -f $d/active.yaml ]; then
    av=$(yq -r '.version' $d/active.yaml)
    eq  "$e: active.yaml version is a string"      '!!str' "$(yq '.version | tag' $d/active.yaml)"
    echo "$VERSIONS" | grep -x "$av" >/dev/null && ok "$e: active version $av is in versions.yaml" || bad "$e: active version $av is not in versions.yaml"
    yes "$e: active.yaml has appName and server"   test -n "$(yq -r '.appName // ""' $d/active.yaml)$(yq -r '.server // ""' $d/active.yaml)"
  fi
done
yes "ApplicationSet parses"                        yq '.' argocd/applicationset.yaml
eq  "ApplicationSet reads environments/*/active.yaml" "mp-upgrade-argoCD-way/environments/*/active.yaml" "$(yq -r '.spec.generators[0].git.files[0].path' argocd/applicationset.yaml)"
eq  "ApplicationSet has no automated sync"       "null" "$(yq '.spec.template.spec.syncPolicy' argocd/applicationset.yaml)"
eq  "ApplicationSet keeps resources on deletion" "true" "$(yq '.spec.syncPolicy.preserveResourcesOnDeletion' argocd/applicationset.yaml)"

# ---------------------------------------------------------------------------------------------------------------------
section "1b apply-customization.sh"
UT=$(mktemp -d); trap 'rm -rf "$UT"' EXIT
printf 'image:\n  registry: r\nspec:\n  org: a\n  list:\n    - one\n  deep:\n    keep: 1\n    over: 1\n' > "$UT/base.yaml"
printf 'spec:\n  org: b\n  list:\n    - two\n  deep:\n    over: 2\n    new: 3\n' > "$UT/ov.yaml"
cp "$UT/base.yaml" "$UT/v.yaml"; ./apply-customization.sh "$UT/ov.yaml" "$UT/v.yaml" >/dev/null
eq "overlay: scalar replaced"                      "b" "$(yq -r '.spec.org' "$UT/v.yaml")"
eq "overlay: list appended, not replaced"          "one,two" "$(yq -r '.spec.list | join(",")' "$UT/v.yaml")"
eq "overlay: maps merged key by key"               "1,2,3" "$(yq -r '[.spec.deep.keep, .spec.deep.over, .spec.deep.new] | join(",")' "$UT/v.yaml")"
eq "overlay: top-level image is kept"              "r" "$(yq -r '.image.registry' "$UT/v.yaml")"
cp "$UT/v.yaml" "$UT/v2.yaml"; ./apply-customization.sh "$UT/ov.yaml" "$UT/v2.yaml" >/dev/null
eq "overlay applied twice appends twice (so files must be applied once: render.sh does)" "one,two,two" "$(yq -r '.spec.list | join(",")' "$UT/v2.yaml")"
printf '.spec.org = "c"\n' > "$UT/e.yq"; cp "$UT/base.yaml" "$UT/v.yaml"; ./apply-customization.sh "$UT/e.yq" "$UT/v.yaml" >/dev/null
eq ".yq: expression applied"                       "c" "$(yq -r '.spec.org' "$UT/v.yaml")"
cp "$UT/base.yaml" "$UT/v.yaml"; ./apply-customization.sh customizations/1.14-certissuer.yq "$UT/v.yaml" >/dev/null
eq "certissuer.yq: no certIssuer, nothing invented" "null" "$(yq '.spec.certIssuer' "$UT/v.yaml")"
printf 'spec:\n  certIssuer:\n    selfSigned: {}\n    tsbCerts: {}\n' > "$UT/ci.yaml"; ./apply-customization.sh customizations/1.14-certissuer.yq "$UT/ci.yaml" >/dev/null
eq "certissuer.yq: selfSigned moved"               "absent|{}|{}" "$(yq -r '(.spec.certIssuer.selfSigned // "absent") + "|" + (.spec.certIssuer.defaultIssuer.selfSigned | tostring) + "|" + (.spec.certIssuer.tsbCerts | tostring)' "$UT/ci.yaml")"
printf 'image:\n  registry: x\n' > "$UT/bad1.yaml"
no  "refused: top-level key other than spec"       ./apply-customization.sh "$UT/bad1.yaml" "$UT/base.yaml"
printf 'x: 1\n' > "$UT/bad.txt"
no  "refused: unknown file type"                   ./apply-customization.sh "$UT/bad.txt" "$UT/base.yaml"
printf 'spec:\n  a: 1\n---\nspec:\n  b: 2\n' > "$UT/multi.yaml"
no  "refused: customization with two documents"    ./apply-customization.sh "$UT/multi.yaml" "$UT/base.yaml"
printf '.secrets.x = "y"\n' > "$UT/sec.yq"; cp "$UT/base.yaml" "$UT/v.yaml"
no  "refused: a customization that adds secrets:"  ./apply-customization.sh "$UT/sec.yq" "$UT/v.yaml"
printf 'a: 1\n---\nb: 2\n' > "$UT/mv.yaml"
no  "refused: a values file with two documents"    ./apply-customization.sh "$UT/ov.yaml" "$UT/mv.yaml"

# ---------------------------------------------------------------------------------------------------------------------
if [ -z "$QUICK" ]; then
  section "2 freshness (downloads the charts)"
  if out=$(./render.sh --check 2>&1); then ok "a fresh render equals everything committed"; else bad "committed files are stale"; echo "$out" | sed 's/^/       /'; fi
fi

# ---------------------------------------------------------------------------------------------------------------------
section "3 structure"
for e in $ENVS; do
  reg=$(yq -r '.image.registry' environments/$e/values.yaml)
  mpname=$(yq -r '.managementPlaneName // "managementplane"' environments/$e/values.yaml)
  hub=$(yq -r '.spec.hub // ""' environments/$e/values.yaml); [ -n "$hub" ] || hub=$reg
  for v in $VERSIONS; do
    m=manifests/$e/$v; w="$e $v"
    eq  "$w: the 6 objects, nothing else"          "$EXPECTED_FILES" "$(ls $m | tr '\n' ' ' | sed 's/ $//')"
    no  "$w: no Secret"                            grep -rq '^kind: Secret' $m
    no  "$w: no Helm hook annotation"              grep -rq 'helm.sh/hook' $m
    eq  "$w: operator image"                       "$reg/tsboperator-server:$v" "$(yq -r '.spec.template.spec.containers[0].image' $m/deployment.yaml)"
    eq  "$w: chart label"                          "managementplane-$v" "$(yq -r '.metadata.labels["helm.sh/chart"]' $m/deployment.yaml)"
    eq  "$w: CR name"                              "$mpname" "$(yq -r '.metadata.name' $m/mpcr.yaml)"
    eq  "$w: CR spec.hub"                          "$hub" "$(yq -r '.spec.hub' $m/mpcr.yaml)"
    eq  "$w: CR namespace is tsb"                  "tsb" "$(yq -r '.metadata.namespace' $m/mpcr.yaml)"
    eq  "$w: operator Deployment namespace is tsb" "tsb" "$(yq -r '.metadata.namespace' $m/deployment.yaml)"
    no  "$w: generated values have no secrets"     yq -e '.secrets' values/$e/$v.yaml
  done
done

# ---------------------------------------------------------------------------------------------------------------------
section "4 content"
for e in $ENVS; do
  for v in $VERSIONS; do
    m=manifests/$e/$v/mpcr.yaml; w="$e $v"; fam=${v%.*}; src=environments/$e/values.yaml
    case "$fam" in 1.14) extra=' | del(.spec.certIssuer)' ;; *) extra="" ;; esac
    eq "$w: nothing outside the customized fields changed"          "$(norm_untouched $src "$extra")" "$(norm_untouched $m "$extra")"
    # the markers
    envnames=$(names $src '.spec.components.apiServer.kubeSpec.deployment.env[]?'); [ -z "$envnames" ] || envnames="$envnames,"
    eq "$w: apiServer env = the environment's, then the cluster batch size"  "${envnames}TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE" "$(names $m '.spec.components.apiServer.kubeSpec.deployment.env[]?')"
    case "$fam" in 1.12) cb=100 ;; *) cb=200 ;; esac
    case "$e" in lab) hb=100 ;; visa-np1) hb=200 ;; visa-np2) hb=300 ;; *) hb="" ;; esac
    eq "$w: TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE is $cb" "$cb" "$(yq -r '.spec.components.apiServer.kubeSpec.deployment.env[] | select(.name == "TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE") | .value' $m)"
    [ -z "$hb" ] || eq "$w: TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE is $hb (the environment's own)" "$hb" "$(yq -r '.spec.components.apiServer.kubeSpec.deployment.env[] | select(.name == "TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE") | .value' $m)"
    eq "$w: both batch sizes are positive integers (the apiServer ignores anything else)" "0" "$(yq '[.spec.components.apiServer.kubeSpec.deployment.env[] | select(.name | test("BATCH_SIZE$")) | select(.value | test("^[1-9][0-9]*$") | not)] | length' $m)"
    eq "$w: webUI podAnnotations family is $fam"                    "$fam" "$(yq -r '.spec.components.webUI.kubeSpec.deployment.podAnnotations["gitops-upgrade-test/family"]' $m)"
    eq "$w: envoy Service annotation customized is true"            "true" "$(yq -r '.spec.components.frontEnvoy.kubeSpec.service.annotations["gitops-upgrade-test/customized"]' $m)"
    eq "$w: envoy Service annotation family is $fam"                "$fam" "$(yq -r '.spec.components.frontEnvoy.kubeSpec.service.annotations["gitops-upgrade-test/family"]' $m)"
    if [ "$v" = "1.14.3012" ]; then want=3012; pn=1; else want=absent; pn=0; fi
    eq "$w: envoy Service annotation patch is $want"                "$want" "$(yq -r '.spec.components.frontEnvoy.kubeSpec.service.annotations["gitops-upgrade-test/patch"] // "absent"' $m)"
    base=$(yq '.spec.components.frontEnvoy.kubeSpec.service.annotations // {} | length' $src)
    eq "$w: envoy Service has only the expected annotations"        "$((base + 2 + pn))" "$(yq '.spec.components.frontEnvoy.kubeSpec.service.annotations | length' $m)"
    # certIssuer
    case "$fam" in
      1.14)
        eq "$w: certIssuer.selfSigned is gone (1.14 moved it)"      "absent" "$(yq '.spec.certIssuer.selfSigned // "absent"' $m)"
        if yq -e '.spec.certIssuer.selfSigned' $src >/dev/null 2>&1; then
          eq "$w: certIssuer.defaultIssuer.selfSigned exists"       '!!map' "$(yq '.spec.certIssuer.defaultIssuer.selfSigned | tag' $m)"
        else
          eq "$w: no certIssuer invented"                           "$(yq '.spec.certIssuer // "absent"' $src)" "$(yq '.spec.certIssuer // "absent"' $m)"
        fi ;;
      *) eq "$w: certIssuer is the environment's own"               "$(yq -o=json -I=0 '(.spec.certIssuer // "absent") | sort_keys(..)' $src)" "$(yq -o=json -I=0 '(.spec.certIssuer // "absent") | sort_keys(..)' $m)" ;;
    esac
  done
done

# golden checks: facts about each test environment that the customizations must leave alone (edit them when you change the samples)
g() { yq -r "$2" "manifests/$1/1.14.3005/mpcr.yaml"; }
if echo "$ENVS" | grep -x lab >/dev/null; then
  eq "golden lab: frontEnvoy replicaCount is 1 (single node)"          "1" "$(g lab '.spec.components.frontEnvoy.kubeSpec.deployment.replicaCount')"
  eq "golden lab: certIssuer.defaultIssuer.selfSigned is {}"           "{}" "$(g lab '.spec.certIssuer.defaultIssuer.selfSigned')"
  eq "golden lab: tsbCerts and clusterIntermediateCAs are kept"        "{}|{}" "$(g lab '.spec.certIssuer.tsbCerts')|$(g lab '.spec.certIssuer.clusterIntermediateCAs')"
  eq "golden lab: elastic stays http, version 7"                       "http|7" "$(g lab '.spec.telemetryStore.elastic.protocol')|$(g lab '.spec.telemetryStore.elastic.version')"
fi
if echo "$ENVS" | grep -x visa-np1 >/dev/null; then
  eq "golden np1: apiServer env keeps the sample's entry first"        "TSB_DISABLE_SEGMENTATION,TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE,TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE" "$(names manifests/visa-np1/1.14.3005/mpcr.yaml '.spec.components.apiServer.kubeSpec.deployment.env[]?')"
  eq "golden np1: both frontEnvoy overlays of the sample are kept"     "Deployment,Service" "$(g visa-np1 '[.spec.components.frontEnvoy.kubeSpec.overlays[].kind] | join(",")')"
  eq "golden np1: the sample's Service type is kept next to the annotations" "LoadBalancer" "$(g visa-np1 '.spec.components.frontEnvoy.kubeSpec.service.type')"
  eq "golden np1: the oap overlay of the sample is kept"               "1" "$(g visa-np1 '.spec.components.oap.kubeSpec.overlays | length')"
fi
if echo "$ENVS" | grep -x visa-np2 >/dev/null; then
  eq "golden np2: CR keeps its name tsbmgmtplane"                      "tsbmgmtplane" "$(g visa-np2 '.metadata.name')"
  eq "golden np2: apiServer env keeps the sample's entries first"      "ENABLE_DNS_HOST_VALIDATION,TSB_DISABLE_SEGMENTATION,TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE,TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE" "$(names manifests/visa-np2/1.14.3005/mpcr.yaml '.spec.components.apiServer.kubeSpec.deployment.env[]?')"
  eq "golden np2: frontEnvoy overlay keeps the sample's 3 patches"    "3" "$(g visa-np2 '.spec.components.frontEnvoy.kubeSpec.overlays[0].patches | length')"
  eq "golden np2: elastic version 6 is kept"                           "6" "$(g visa-np2 '.spec.telemetryStore.elastic.version')"
fi

# ---------------------------------------------------------------------------------------------------------------------
section "5 versions"
# what each hop changes in the CR (everything except the chart labels), per environment
chg() { diff <(yq '... comments = "" | .spec | sort_keys(..)' manifests/$1/$2/mpcr.yaml) <(yq '... comments = "" | .spec | sort_keys(..)' manifests/$1/$3/mpcr.yaml) | grep -c '^[<>]' ; }
for e in $ENVS; do
  eq "$e: 1.12.8 -> 1.12.11 changes no CR spec"                         "0" "$(chg $e 1.12.8 1.12.11)"
  eq "$e: 1.14.3005 -> 1.14.3012 changes exactly one line (the patch annotation)" "1" "$(chg $e 1.14.3005 1.14.3012)"
  eq "$e: 1.12.11 -> 1.14.3005 changes only certIssuer and the three markers" "$(norm_untouched manifests/$e/1.12.11/mpcr.yaml ' | del(.spec.certIssuer)')" "$(norm_untouched manifests/$e/1.14.3005/mpcr.yaml ' | del(.spec.certIssuer)')"
done
for e in $ENVS; do
  imgs=$(for v in $VERSIONS; do yq -r '.spec.template.spec.containers[0].image' manifests/$e/$v/deployment.yaml; done | sort -u | wc -l | tr -d ' ')
  eq "$e: every version has its own operator image"           "$(echo "$VERSIONS" | wc -l | tr -d ' ')" "$imgs"
done
for v in $VERSIONS; do yes "crds/$v exists"                   test -n "$(ls crds/$v 2>/dev/null)"; done

# ---------------------------------------------------------------------------------------------------------------------
section "6 selector"
for e in $ENVS; do
  [ -f environments/$e/active.yaml ] || { ok "$e: no active.yaml, rendered only (never deployed)"; continue; }
  av=$(yq -r '.version' environments/$e/active.yaml)
  yes "$e: manifests for the active version $av exist"        test -d manifests/$e/$av
  yes "$e: values for the active version $av exist"           test -f values/$e/$av.yaml
  tmpl=$(yq -r '.spec.template.spec.source.path' argocd/applicationset.yaml)
  p=$(echo "$tmpl" | sed "s#{{ .path.basename }}#$e#; s#{{ .version }}#$av#; s#^mp-upgrade-argoCD-way/##")
  yes "$e: the ApplicationSet path ($p) exists"               test -d "$p"
  yes "$e: check-hop passes for the committed state"          ./check-hop.sh $e
  # negative: a version that may not be the previous one must be refused
  bad_from=""
  for c in $VERSIONS; do
    [ "$c" = "$av" ] && continue
    yq -r ".hops[\"$av\"][]" versions.yaml | grep -x "$c" >/dev/null || { bad_from=$c; break; }
  done
  if [ -n "$bad_from" ]; then no "$e: a hop from $bad_from to $av is refused"  ./check-hop.sh $e $bad_from; fi
  for c in $(yq -r ".hops[\"$av\"][]" versions.yaml); do yes "$e: a hop from $c to $av is allowed" ./check-hop.sh $e $c; done
done

# ---------------------------------------------------------------------------------------------------------------------
if [ -z "$QUICK" ]; then
  section "7 guards (on a temporary copy)"
  COPY=$(mktemp -d); trap 'rm -rf "$COPY"' EXIT
  cp -R . "$COPY/r"; ( cd "$COPY/r" || exit 1
    # a Secret in the values must stop the render
    printf '\nsecrets:\n  tsb:\n    adminPassword: x\n' >> environments/lab/values.yaml
    if ./render.sh lab 1.12.11 >/dev/null 2>&1; then echo "FAIL secrets-in-values"; else echo "ok secrets-in-values"; fi
    cp "$OLDPWD/environments/lab/values.yaml" environments/lab/values.yaml
    # a changed value without a re-render must be reported as stale
    yq -i '.spec.organization = "someone-else"' environments/lab/values.yaml
    if ./render.sh --check >/dev/null 2>&1; then echo "FAIL stale-render"; else echo "ok stale-render"; fi
    cp "$OLDPWD/environments/lab/values.yaml" environments/lab/values.yaml
    # a customization of an unknown type, or with a key other than spec, must stop the render
    printf 'x: 1\n' > customizations/bad.txt
    yq -i '.common += ["customizations/bad.txt"]' versions.yaml
    if ./render.sh lab 1.12.11 >/dev/null 2>&1; then echo "FAIL bad-customization-type"; else echo "ok bad-customization-type"; fi
    cp "$OLDPWD/versions.yaml" versions.yaml
    printf 'image:\n  registry: evil\n' > customizations/bad.yaml
    yq -i '.common += ["customizations/bad.yaml"]' versions.yaml
    if ./render.sh lab 1.12.11 >/dev/null 2>&1; then echo "FAIL bad-customization-key"; else echo "ok bad-customization-key"; fi
    cp "$OLDPWD/versions.yaml" versions.yaml
    # a customization file that versions.yaml does not list is reported by the tests (dead file)
    printf 'spec: {}\n' > customizations/unused.yaml
    out=$(./test.sh --quick 2>&1 || true)
    if echo "$out" | grep 'is not listed in versions.yaml' >/dev/null; then echo "ok dead-customization"; else echo "FAIL dead-customization"; fi
    command rm -f customizations/unused.yaml customizations/bad.yaml customizations/bad.txt
    # recording a version Argo CD is not deploying must be refused (before it touches the cluster)
    out=$(SECRETS_MODE=keep ./record-in-helm.sh lab 1.12.8 2>&1 || true)
    if echo "$out" | grep 'says version' >/dev/null; then echo "ok record-wrong-version"; else echo "FAIL record-wrong-version"; fi
    # without a secrets choice it must refuse
    out=$(./record-in-helm.sh lab "$(yq -r '.version' environments/lab/active.yaml)" 2>&1 || true)
    if echo "$out" | grep 'Choose how the Secrets' >/dev/null; then echo "ok record-needs-secrets-choice"; else echo "FAIL record-needs-secrets-choice"; fi
  ) > "$COPY/guards.txt" 2>&1
  while IFS= read -r line; do
    case "$line" in ok\ *) ok "guard: ${line#ok }" ;; FAIL\ *) bad "guard: ${line#FAIL }" ;; esac
  done < "$COPY/guards.txt"
  [ "$(grep -c -E '^(ok|FAIL) ' "$COPY/guards.txt")" = "7" ] || bad "guards: expected 7 guard results, got $(grep -c -E '^(ok|FAIL) ' "$COPY/guards.txt"). Output: $(head -c 600 "$COPY/guards.txt")"
fi

echo
if [ "$FAIL" = 0 ]; then echo "ALL $PASS CHECKS PASSED"; exit 0; fi
echo "$FAIL FAILED, $PASS passed"; exit 1
