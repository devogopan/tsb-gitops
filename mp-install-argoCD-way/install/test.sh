#!/usr/bin/env bash
# Local tests for the render pipeline of the MP install. No cluster needed.
#
#   ./test.sh            everything (downloads the charts: needs network; about 1 minute)
#   ./test.sh --quick    only the checks on the committed files (no network, a few seconds)
#   ./test.sh -v         also print every passing check
#
# Exit 0 = all checks passed. Run it before every push. A failed check names what is wrong.
#
#   1 inputs      versions.yaml, customization files, the environment's values, the mp and mp-secrets Applications, the root Application, the ExternalSecrets
#   1b runner     apply-customization.sh on small samples
#   2 freshness   a fresh render equals what is committed (catches "changed values, forgot to render")   [full only]
#   3 structure   per environment and version: the 6 objects, no Secret, operator image, CR settings, certIssuer, sync-wave
#   4 versions    both versions render, install and upgrade CRs are the same except the labels
#   5 selector    the mp Application points to a rendered version and its second path exists
#   6 guards      the safety stops work: a Secret in values, a stale render, a bad customization file   [full only]
#   9 cp-preflight the CP preflight (../../cp-install-argoCD-way): Job script, RBAC, ExternalSecrets, Application, CP values
#   8 postflight the hourly check of the running MP: script, CronJob, read-only RBAC, expected version
#   7 security    no Job can read a Secret or mint a token, credentials are hooks the Jobs delete, the store is restricted,
#                 and (full only) the ExternalSecret templates produce the same Secrets as the chart, with fake values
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
MPAPP=argocd/mp-application.yaml
PRE=../preflight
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
eq  "mp Application has NO automated sync (you sync it by hand)" "null" "$(yq '.spec.syncPolicy.automated' $MPAPP)"
eq  "mp Application has no sync-wave (it is not part of the root)" "null" "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $MPAPP)"
eq  "mp Application has no finalizer (deleting it must leave the MP running)" "null" "$(yq '.metadata.finalizers' $MPAPP)"
eq  "mp Application is not in a folder the root reads" "0" "$(grep -l 'name: mp$' $PRE/prereqs/apps/*.yaml 2>/dev/null | wc -l | tr -d ' ')"
yes "root Application parses"                      yq '.' $ROOT
eq  "root Application reads only the preflight apps (not the MP)" "mp-install-argoCD-way/preflight/prereqs/apps" "$(yq -r '.spec.source.path' $ROOT)"
eq  "root Application has no finalizer"            "null" "$(yq '.metadata.finalizers' $ROOT)"
for f in $PRE/prereqs/apps/*.yaml; do
  yes "$f has a sync-wave"                         test -n "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"] // ""' $f)"
done
eq  "mp-secrets Application is wave 2 (before the check, wave 3)" "2" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' $PRE/prereqs/apps/mp-secrets.yaml)"
eq  "mp-secrets Application reads secrets/in-cluster" "mp-install-argoCD-way/install/secrets/in-cluster" "$(yq -r '.spec.source.path' $PRE/prereqs/apps/mp-secrets.yaml)"
eq  "mp-secrets Application deploys to namespace tsb" "tsb" "$(yq -r '.spec.destination.namespace' $PRE/prereqs/apps/mp-secrets.yaml)"
eq  "ExternalSecrets create admin, postgres and elastic credentials" "admin-credentials,postgres-credentials,elastic-credentials" "$(yq -r '[.metadata.name] | join(",")' secrets/in-cluster/externalsecrets.yaml | paste -sd, -)"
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
mpath=$(yq -r '.spec.source.path' $MPAPP)
mver=${mpath##*/}; menv=$(basename "$(dirname "$mpath")")
echo "$VERSIONS" | grep -x "$mver" >/dev/null && ok "mp Application version $mver is in versions.yaml" || bad "mp Application version $mver is not in versions.yaml"
yes "manifests for $menv $mver exist (path of the mp Application)"   test -d "manifests/$menv/$mver"
yes "values for $menv $mver exist"                                    test -f "values/$menv/$mver.yaml"
yes "secrets/$menv exists (read by mp-secrets)"                       test -d "secrets/$menv"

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

# ---------------------------------------------------------------------------------------------------------------------
section "7 security"
CHK=$PRE/check; ISY=$PRE/image-sync
for d in $CHK $ISY; do
  n=$(basename $d)
  eq "$n: no Role grants read, create or list on Secrets (delete by name only)" "0" "$(yq -r 'select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select(.resources[] == "secrets") | .verbs[]' $d/rbac.yaml | grep -v '^---$' | grep -v '^delete$' | wc -l | tr -d ' ')"
  eq "$n: every Secret delete rule is limited by resourceNames" "0" "$(yq -r 'select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select(.resources[] == "secrets") | select(has("resourceNames") | not) | .verbs[]' $d/rbac.yaml | grep -v '^---$' | wc -l | tr -d ' ')"
  no "$n: no permission to create service account tokens" grep -q 'serviceaccounts/token' $d/rbac.yaml
  no "$n: no ClusterRole rule on Secrets"          sh -c "yq -r 'select(.kind == \"ClusterRole\") | .rules[] | .resources[]' $d/rbac.yaml | grep -qx secrets"
  eq "$n: ExternalSecrets are sync hooks (credentials exist only during the run)" "0" "$(yq -r 'select(.kind == "ExternalSecret") | .metadata.annotations["argocd.argoproj.io/hook"] // "none"' $d/externalsecrets.yaml | grep -v '^---$' | grep -vx Sync | wc -l | tr -d ' ')"
done
for f in $CHK/job.yaml $ISY/job.yaml; do
  n=$(echo $f | sed 's#.*/preflight/##')
  yes "$n: the Job deletes its ExternalSecrets on exit (trap)"    grep -q 'trap cleanup EXIT' $f
  yes "$n: the Job deletes the ExternalSecrets by name"           grep -q 'delete externalsecret' $f
  no  "$n: the script never reads a Secret"                       grep -Eq 'get secret|get secrets|-o jsonpath=.\{\.data' $f
  no  "$n: the script never asks for a token"                     grep -Eq 'create token|X-Vault-Token|auth/kubernetes/login' $f
  no  "$n: the script never prints a secret variable"             grep -Eq 'echo[^|;]*\$\{?(PGPASSWORD|ELASTIC_PASSWORD|TCTL_IMAGE_SYNC_APIKEY|JWT|TOKEN)' $f
done
eq "ClusterSecretStore is limited to the namespaces that need it" "cp-preflight,image-sync,istio-system,mp-preflight,tsb" "$(yq -r '.spec.conditions[0].namespaces | sort | join(",")' $PRE/prereqs/eso-store/clustersecretstore.yaml)"
eq "the check sees the image lists only in the image-sync namespace, one ConfigMap" "image-sync-images" "$(yq -r 'select(.kind == "Role" and .metadata.namespace == "image-sync") | .rules[0].resourceNames[0]' $CHK/rbac.yaml | grep -v '^---$')"
no "no Secret is rendered or stored in Git (manifests, values, secrets/)" grep -rq '^kind: Secret$' manifests values secrets

if [ -z "$QUICK" ]; then
  # The ExternalSecret templates must produce the same Secrets as the chart does from `secrets:`. Fake values only.
  TT=$(mktemp -d); V1=$(echo "$VERSIONS" | head -1); E1=$(echo $ENVS | awk '{print $1}')
  if helm pull managementplane --repo "${CHART_REPO:-https://charts.dl.tetrate.io/public/helm/charts/}" --version "$V1" --untar --untardir "$TT" >/dev/null 2>&1; then
    helm template mp "$TT/managementplane" --namespace tsb -f values/$E1/$V1.yaml \
      --set secrets.tsb.adminPassword=FakeAdmin-1 --set secrets.postgres.username=fakepg --set secrets.postgres.password=FakePg-1 \
      --set secrets.elasticsearch.username=fakees --set secrets.elasticsearch.password=FakeEs-1 --no-hooks > "$TT/chart.yaml" 2>"$TT/helm.err"
    yq -o=json -I=0 'select(.kind == "Secret")' "$TT/chart.yaml" > "$TT/chart-secrets.json"
    yq -o=json -I=0 '.' secrets/$E1/externalsecrets.yaml > "$TT/es.json"
    out=$(python3 -I - "$TT/chart-secrets.json" "$TT/es.json" <<'PY'
import sys, json, re, hashlib, base64
def docs(p): return [json.loads(l) for l in open(p) if l.strip()]
chart = {d["metadata"]["name"]: {k: base64.b64decode(v).decode() for k, v in d.get("data", {}).items()} for d in docs(sys.argv[1])}
ess = {d["metadata"]["name"]: d for d in docs(sys.argv[2])}
fake = {"admin-credentials": {"password": "FakeAdmin-1"}, "postgres-credentials": {"username": "fakepg", "password": "FakePg-1"}, "elastic-credentials": {"username": "fakees", "password": "FakeEs-1"}}
def render(t, v):
    def sub(m):
        e = m.group(1).strip()
        if "|" in e:
            k, f = [x.strip() for x in e.split("|")]
            assert f == "sha256sum", "template function not covered by this test: " + f
            return hashlib.sha256(v[k.lstrip(".")].encode()).hexdigest()
        return v[e.lstrip(".")]
    return re.sub(r"\{\{(.*?)\}\}", sub, t)
def norm(t): return [l.strip() for l in t.splitlines() if l.strip()]
bad = []
for name, vals in fake.items():
    if name not in ess or name not in chart: bad.append(name + ": missing"); continue
    tpl = ess[name]["spec"]["target"]["template"]["data"]
    got = {k: render(v, vals) for k, v in tpl.items()}
    want = chart[name]
    for k in want:
        if k not in got: bad.append(name + "/" + k + ": the chart makes it, the ExternalSecret does not"); continue
        if name == "postgres-credentials" and k == "config.yaml":
            if re.findall(r"(?:username|password): >-\s+(\S+)", got[k]) != re.findall(r"(?:username|password): >-\s+(\S+)", want[k]): bad.append(name + "/" + k + ": differs")
        elif norm(got[k]) != norm(want[k]): bad.append(name + "/" + k + ": differs")
    for k in got:
        if k not in want: bad.append(name + "/" + k + ": the ExternalSecret makes it, the chart does not")
print("\n".join(bad) if bad else "same")
PY
)
    eq "ExternalSecret templates produce the same Secrets as the chart (fake values)" "same" "$out"
  else
    bad "ExternalSecret template test: cannot download the chart"
  fi
  rm -rf "$TT"
fi

# ---------------------------------------------------------------------------------------------------------------------
section "8 postflight"
PF=../postflight
yes "postflight script has valid shell syntax"      sh -n $PF/postflight.sh
if command -v kubectl >/dev/null; then yes "postflight kustomization renders" sh -c "kubectl kustomize $PF >/dev/null"; fi
eq  "postflight version is the version the mp Application installs" "$mver" "$(yq -r '.data.EXPECTED_VERSION' $PF/config.yaml)"
eq  "CronJob runs every hour"                       "0 * * * *" "$(yq -r '.spec.schedule' $PF/cronjob.yaml)"
eq  "CronJob does not overlap itself"               "Forbid" "$(yq -r '.spec.concurrencyPolicy' $PF/cronjob.yaml)"
eq  "CronJob is not suspended in Git"               "null" "$(yq '.spec.suspend' $PF/cronjob.yaml)"
eq  "CronJob and the sync Job use the same script"  "mp-postflight-script" "$(yq -r '.spec.jobTemplate.spec.template.spec.volumes[0].configMap.name' $PF/cronjob.yaml)"
eq  "the sync Job uses the same script"             "mp-postflight-script" "$(yq -r '.spec.template.spec.volumes[0].configMap.name' $PF/job.yaml)"
eq  "the sync Job is a Sync hook (runs at every sync)" "Sync" "$(yq -r '.metadata.annotations["argocd.argoproj.io/hook"]' $PF/job.yaml)"
yes "postflight Application parses and reads the postflight folder" test "$(yq -r '.spec.source.path' $PF/application.yaml)" = "mp-install-argoCD-way/postflight"
eq  "postflight Application syncs automatically, no prune" "false" "$(yq '.spec.syncPolicy.automated.prune' $PF/application.yaml)"
eq  "no Role grants any verb on Secrets"            "0" "$(yq -r 'select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select(.resources[] == "secrets") | .verbs[]' $PF/rbac.yaml | grep -v '^---$' | wc -l | tr -d ' ')"
eq  "no write verb in the tsb Role (read-only)"     "0" "$(yq -r 'select(.kind == "Role" and .metadata.namespace == "tsb") | .rules[] | .verbs[]' $PF/rbac.yaml | grep -v '^---$' | grep -Ev '^(get|list)$' | wc -l | tr -d ' ')"
no  "no permission to create service account tokens" grep -q 'serviceaccounts/token' $PF/rbac.yaml
no  "the script never reads a Secret"               grep -Eq 'get secret|get secrets' $PF/postflight.sh
no  "the script never asks for a token"             grep -Eq 'create token|X-Vault-Token|auth/kubernetes/login' $PF/postflight.sh

# ---------------------------------------------------------------------------------------------------------------------
section "9 cp-preflight"
CPD=../../cp-install-argoCD-way
CPF=$CPD/preflight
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
CPV=$CPD/install/environments/in-cluster/values.yaml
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
BND='.spec.components.xcp.isolationBoundaries'
eq  "isolation boundary global has the revision default" "1" "$(yq "[$BND[] | select(.name == \"global\") | .revisions[] | select(.name == \"default\")] | length" $CPV)"
eq  "the revision default is only in global"        "1" "$(yq "[$BND[] | .revisions[] | select(.name == \"default\")] | length" $CPV)"
eq  "revision names are unique"                     "$(yq "[$BND[].revisions[].name] | length" $CPV)" "$(yq "[$BND[].revisions[].name] | unique | length" $CPV)"
eq  "revision names are valid (lowercase, digits, '-', max 56)" "0" "$(yq -r "$BND[].revisions[].name" $CPV | grep -Evc '^[a-z0-9]([-a-z0-9]{0,54}[a-z0-9])?$')"
eq  "every revision has an istio: section (required)" "0" "$(yq "[$BND[].revisions[] | select(has(\"istio\") | not)] | length" $CPV)"
eq  "the CNI revision is one of the revisions"      "1" "$(yq "[$BND[].revisions[].name | select(. == \"$(yq -r '.spec.components.istio.kubeSpec.CNI.revision' $CPV)\")] | length" $CPV)"
eq  "the operator has ISTIO_ISOLATION_BOUNDARIES=true" "true" "$(yq -r '.operator.deployment.env[] | select(.name == "ISTIO_ISOLATION_BOUNDARIES") | .value' $CPV)"
eq  "at most one overlays entry per object in the values" "0" "$(yq "[$BND[].revisions[].istio.kubeSpec.overlays // [] | group_by(.name) | .[] | select(length > 1)] | length" $CPV)"

echo
if [ "$FAIL" = 0 ]; then echo "ALL $PASS CHECKS PASSED"; exit 0; fi
echo "$FAIL FAILED, $PASS passed"; exit 1
