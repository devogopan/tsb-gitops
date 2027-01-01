#!/bin/sh
# Check after an MP upgrade. Read-only. It runs at every sync of the Application (mp-upgrade-postflight-<cluster>).
#   1 ManagementPlane   phase INSTALLED, every component INSTALLED, the version is TARGET_VERSION
#   2 workloads         every Deployment in tsb is ready, no pod crash-looping, restarts counted (WARN)
#   3 certificates      every Certificate in tsb is Ready, none close to expiry
#   4 issuers and ESO   ClusterIssuers and the ClusterSecretStore are Ready, the ExternalSecrets of tsb are synced
#   5 vault             reachable, unsealed
#   6 front envoy       answers over TLS and its certificate chain verifies against the public certificate of Y
#   7 controlplane      (when CP_NAMESPACE is set) the XCP edge of the ControlPlane on this cluster is connected to the MP
# OAP scaled to 0 (OAP_DEPLOYMENT, CP_OAP_DEPLOYMENT): the phase FAILED and the lost OAP connections are WARN, not FAIL. The XCP edge stays a FAIL.
# It does not depend on the install: no mp-postflight, no install Application. It works on a cluster where TSB was installed by hand:
# an empty ISSUERS, ESO_STORE, VAULT_ADDR or ENVOY_ADDR, or CHECK_CERTIFICATES=false, skips that check (SKIP), for a cluster without cert-manager, ESO or Vault.
# SECURITY: it never reads a Secret, never gets a Vault token and never prints a value. It reads status only.
# PASS / WARN / FAIL lines. The result goes to ConfigMap mp-upgrade-postflight-last. Exit 1 on any FAIL.
set -u
NS="$MP_NAMESPACE"
D="$(mktemp -d)"; : > "$D/fail"; : > "$D/warn"
pass() { echo "PASS: $1"; }
warn() { echo "WARN: $1"; printf '%s\n' "$1" >> "$D/warn"; }
fail() { echo "FAIL: $1"; printf '%s\n' "$1" >> "$D/fail"; }
join() { tr '\n' '|' | sed 's/|$//'; }
for t in kubectl jq curl; do command -v "$t" >/dev/null 2>&1 || { echo "missing tool in image: $t"; exit 1; }; done
command -v openssl >/dev/null 2>&1 || apk add --no-cache openssl >/dev/null 2>&1 || true
echo "postflight $(date -u +%Y-%m-%dT%H:%M:%SZ) target version $TARGET_VERSION"

# ---------- 1. ManagementPlane ----------
OAP_OFF=no
oapr="$(kubectl -n "$NS" get deploy "${OAP_DEPLOYMENT:-oap}" -o jsonpath='{.spec.replicas}' 2>/dev/null)"
[ "$oapr" = 0 ] && OAP_OFF=yes
if kubectl -n "$NS" get managementplane "$MP_NAME" -o json > "$D/mp.json" 2>"$D/mp.err"; then
  phase="$(jq -r '.status.phase // "unknown"' "$D/mp.json")"
  badlist="$(jq -r --arg off "$OAP_OFF" '[.status.components | paths(type == "object" and has("status")) as $p | {n: ($p | map(tostring) | join(".")), s: getpath($p).status} | select(.s != "INSTALLED") | select(($off == "yes" and (.n | test("^oap($|\\.)"))) | not) | "\(.n)=\(.s)"] | join(", ")' "$D/mp.json")"
  oapbad="$(jq -r '[.status.components | paths(type == "object" and has("status")) as $p | select(($p | map(tostring) | join(".")) | test("^oap($|\\.)")) | select(getpath($p).status != "INSTALLED")] | length' "$D/mp.json" 2>/dev/null)"
  if [ "$phase" = "INSTALLED" ]; then pass "managementplane: phase INSTALLED"
  elif [ "$OAP_OFF" = yes ] && [ -z "$badlist" ]; then warn "managementplane: phase is $phase, only because OAP is scaled to 0 (every other component is INSTALLED)"
  else fail "managementplane: phase is $phase$(jq -r '[.status.conditions[]? | select(.status != "True") | "\(.type)=\(.status) \(.message // .reason // "")"] | join("; ") | if . == "" then "" else " (" + .[0:300] + ")" end' "$D/mp.json")"; fi
  total="$(jq -r '[.status.components | .. | objects | select(has("status"))] | length' "$D/mp.json")"
  if [ "$OAP_OFF" = yes ] && [ "${oapbad:-0}" -gt 0 ] && [ -z "$badlist" ]; then warn "managementplane: OAP is not installed, ${OAP_DEPLOYMENT:-oap} is scaled to 0 (the other components are INSTALLED)"
  elif [ "$total" -gt 0 ] && [ -z "$badlist" ]; then pass "managementplane: all $total components INSTALLED"; else fail "managementplane: components not INSTALLED: ${badlist:-none reported} (of $total)"; fi
  ver="$(jq -r '.status.tsbVersion // "unknown"' "$D/mp.json")"
  if [ "$ver" = "v$TARGET_VERSION" ]; then pass "managementplane: version $ver"; else fail "managementplane: version is $ver, expected v$TARGET_VERSION (the upgrade did not take effect, or is not finished)"; fi
else
  fail "managementplane: cannot read $NS/$MP_NAME: $(head -c 200 "$D/mp.err" | tr '\n' ' ')"
fi

# ---------- 2. workloads ----------
kubectl -n "$NS" get deploy -o json > "$D/deploy.json" 2>/dev/null
notready="$(jq -r '[.items[] | select((.status.readyReplicas // 0) < (.spec.replicas // 1)) | "\(.metadata.name)(\(.status.readyReplicas // 0)/\(.spec.replicas // 1) ready)"] | join(" ")' "$D/deploy.json")"
n="$(jq '.items | length' "$D/deploy.json")"
if [ "$n" -gt 0 ] && [ -z "$notready" ]; then pass "workloads: all $n Deployments ready in $NS"; else fail "workloads: not ready in $NS: ${notready:-no Deployments found}"; fi
kubectl -n "$NS" get pods -o json > "$D/pods.json" 2>/dev/null
crash="$(jq -r '[.items[] | .metadata.name as $p | (.status.containerStatuses // [])[] | select(.state.waiting.reason == "CrashLoopBackOff" or .state.waiting.reason == "ImagePullBackOff" or .state.waiting.reason == "ErrImagePull") | "\($p)/\(.name)(\(.state.waiting.reason))"] | unique | join(" ")' "$D/pods.json")"
if [ -z "$crash" ]; then pass "workloads: no pod crash-looping or failing to pull"; else fail "workloads: pods failing: $crash"; fi
restarts="$(jq -r --argjson m "$RESTART_WARN" '[.items[] | .metadata.name as $p | (.status.containerStatuses // [])[] | select(.restartCount > $m) | "\($p)(\(.restartCount))"] | join(" ")' "$D/pods.json")"
if [ -z "$restarts" ]; then pass "workloads: no container restarted more than $RESTART_WARN times"; else warn "workloads: many restarts: $restarts"; fi

# ---------- 3. certificates ----------
if [ "${CHECK_CERTIFICATES:-true}" = true ]; then
  kubectl -n "$NS" get certificate -o json > "$D/certs.json" 2>/dev/null
  nc="$(jq '.items | length' "$D/certs.json")"
  notrdy="$(jq -r '[.items[] | select(([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 0) | "\(.metadata.name)(\(([.status.conditions[]? | select(.type == "Ready")][0].message // "no Ready condition") | .[0:120]))"] | join(" ")' "$D/certs.json")"
  if [ "$nc" -gt 0 ] && [ -z "$notrdy" ]; then pass "certificates: all $nc Certificates Ready in $NS"; else fail "certificates: not Ready: ${notrdy:-none found}"; fi
  soon="$(jq -r --argjson w "$EXPIRY_WARN_DAYS" '[.items[] | select(.status.notAfter) | {n: .metadata.name, d: (((.status.notAfter | fromdateiso8601) - now) / 86400 | floor)} | select(.d < $w) | "\(.n)(\(.d)d)"] | join(" ")' "$D/certs.json")"
  gone="$(jq -r '[.items[] | select(.status.notAfter) | {n: .metadata.name, d: (((.status.notAfter | fromdateiso8601) - now) / 86400 | floor)} | select(.d < 3) | "\(.n)(\(.d)d)"] | join(" ")' "$D/certs.json")"
  if [ -n "$gone" ]; then fail "certificates: expire in less than 3 days: $gone"
  elif [ -n "$soon" ]; then warn "certificates: expire in less than $EXPIRY_WARN_DAYS days: $soon"
  else pass "certificates: none expires within $EXPIRY_WARN_DAYS days"; fi
else
  echo "SKIP: certificates: CHECK_CERTIFICATES is not true (no cert-manager Certificates in this MP)"
fi

# ---------- 4. issuers and ESO ----------
[ -n "${ISSUERS:-}" ] || echo "SKIP: issuers: ISSUERS is empty (no cert-manager ClusterIssuers to check)"
for iss in ${ISSUERS:-}; do
  r="$(kubectl get clusterissuer "$iss" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  if [ "$r" = "True" ]; then pass "issuer: ClusterIssuer $iss is Ready"; else fail "issuer: ClusterIssuer $iss is not Ready (status '${r:-missing}')"; fi
done
if [ -n "${ESO_STORE:-}" ]; then
  r="$(kubectl get clustersecretstore "$ESO_STORE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  if [ "$r" = "True" ]; then pass "eso: ClusterSecretStore $ESO_STORE is Ready"; else fail "eso: ClusterSecretStore $ESO_STORE is not Ready (status '${r:-missing}')"; fi
  kubectl -n "$NS" get externalsecret -o json > "$D/es.json" 2>/dev/null
  notsync="$(jq -r '[.items[] | select(([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 0) | "\(.metadata.name)(\(([.status.conditions[]? | select(.type == "Ready")][0].message // "no Ready condition") | .[0:120]))"] | join(" ")' "$D/es.json")"
  ne="$(jq '.items | length' "$D/es.json")"
  if [ "$ne" -gt 0 ] && [ -z "$notsync" ]; then pass "eso: all $ne ExternalSecrets in $NS are synced"; else fail "eso: ExternalSecrets not synced in $NS: ${notsync:-none found}"; fi
else
  echo "SKIP: eso: ESO_STORE is empty (no External Secrets Operator: the ClusterSecretStore and the ExternalSecrets are not checked)"
fi

# ---------- 5. vault ----------
if [ -n "${VAULT_ADDR:-}" ]; then
  code="$(curl -s --max-time 10 -o "$D/vault.json" -w '%{http_code}' "$VAULT_ADDR/v1/sys/health" 2>/dev/null || true)"
  case "$code" in
    200) pass "vault: $VAULT_ADDR reachable, initialized, unsealed" ;;
    429) warn "vault: $VAULT_ADDR is a standby node" ;;
    503) fail "vault: $VAULT_ADDR is sealed" ;;
    501) fail "vault: $VAULT_ADDR is not initialized" ;;
    *)   fail "vault: $VAULT_ADDR not reachable from the cluster (answered '${code:-none}')" ;;
  esac
else
  echo "SKIP: vault: VAULT_ADDR is empty (no Vault to check)"
fi

# ---------- 6. front envoy ----------
if [ -n "${ENVOY_ADDR:-}" ]; then
  http="$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' "https://$ENVOY_ADDR/" 2>/dev/null || true)"
  case "$http" in
    000|"") fail "envoy: https://$ENVOY_ADDR/ does not answer" ;;
    5??)    fail "envoy: https://$ENVOY_ADDR/ answered $http" ;;
    *)      pass "envoy: https://$ENVOY_ADDR/ answers (HTTP $http)" ;;
  esac
  if [ -n "${VAULT_ADDR:-}" ]; then
    curl -s --max-time 10 "$VAULT_ADDR/v1/pki_tsb_certs/ca/pem" > "$D/y.pem" 2>/dev/null
    if command -v openssl >/dev/null 2>&1 && [ -s "$D/y.pem" ]; then
      out="$(echo | openssl s_client -connect "$ENVOY_ADDR" -CAfile "$D/y.pem" -partial_chain 2>/dev/null | grep -E 'Verify return code|Verification' | head -1)"
      case "$out" in
        *"return code: 0"*|*"Verification: OK"*) pass "envoy: the certificate served by the front envoy verifies against Y" ;;
        *) fail "envoy: the certificate served by the front envoy does not verify against Y (${out:-no answer})" ;;
      esac
    else
      warn "envoy: certificate chain not checked (no openssl, or Vault did not return the certificate of Y)"
    fi
  else
    echo "SKIP: envoy: certificate chain not checked (VAULT_ADDR is empty: the certificate of Y is read from Vault)"
  fi
else
  echo "SKIP: envoy: ENVOY_ADDR is empty (front envoy not checked)"
fi

# ---------- 7. controlplane ----------
if [ -n "${CP_NAMESPACE:-}" ]; then
  if kubectl -n "$CP_NAMESPACE" get controlplane "$CP_NAME" -o json > "$D/cp.json" 2>"$D/cp.err"; then
    cphase="$(jq -r '.status.phase // "unknown"' "$D/cp.json")"
    conn="$(jq -r '.status.managementPlaneConnection.connected | if . == null then "unknown" else tostring end' "$D/cp.json")"
    edge="$(jq -r '.status.components.xcp.edge.connected | if . == null then "unknown" else tostring end' "$D/cp.json")"
    cpoap="$(kubectl -n "$CP_NAMESPACE" get deploy "${CP_OAP_DEPLOYMENT:-oap-deployment}" -o jsonpath='{.spec.replicas}' 2>/dev/null)"
    if [ "$edge" = true ]; then pass "controlplane: the XCP edge of $CP_NAMESPACE/$CP_NAME is connected to the MP"
    elif [ "${CP_REQUIRE_CONNECTED:-true}" = "true" ]; then fail "controlplane: the XCP edge of $CP_NAMESPACE/$CP_NAME is not connected to the MP (connected=$edge)"
    else warn "controlplane: XCP edge connected=$edge"; fi
    if [ "$conn" = "true" ]; then pass "controlplane: managementPlaneConnection connected (phase $cphase)"
    elif [ "$cpoap" = 0 ] && [ "$edge" = true ]; then warn "controlplane: managementPlaneConnection is $conn, ${CP_OAP_DEPLOYMENT:-oap-deployment} is scaled to 0 and the XCP edge is connected (phase $cphase)"
    elif [ "${CP_REQUIRE_CONNECTED:-true}" = "true" ]; then fail "controlplane: managementPlaneConnection is $conn (phase $cphase)"
    else warn "controlplane: managementPlaneConnection is $conn (phase $cphase)"; fi
  else
    fail "controlplane: cannot read $CP_NAMESPACE/$CP_NAME: $(head -c 200 "$D/cp.err" | tr '\n' ' ')"
  fi
else
  echo "SKIP: controlplane: CP_NAMESPACE is empty, no ControlPlane checked"
fi

# ---------- result ----------
NF="$(wc -l < "$D/fail" | tr -d ' ')"; NW="$(wc -l < "$D/warn" | tr -d ' ')"
if [ "$NF" = 0 ]; then RESULT=pass; else RESULT=fail; fi
[ "$NF" = 0 ] || { echo "=== FAILED ($NF) ==="; sed 's/^/  - /' "$D/fail"; echo "=== end of failures ==="; }
echo "RESULT: $RESULT ($NF failures, $NW warnings)"
CM=mp-upgrade-postflight-last
kubectl -n mp-upgrade-postflight get configmap "$CM" >/dev/null 2>&1 || kubectl -n mp-upgrade-postflight create configmap "$CM" >/dev/null 2>&1
kubectl -n mp-upgrade-postflight patch configmap "$CM" --type merge -p "$(jq -nc \
  --arg r "$RESULT" --arg f "$(join < "$D/fail")" --arg w "$(join < "$D/warn")" \
  --arg v "$TARGET_VERSION" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{data: {result: $r, failures: $f, warnings: $w, expectedVersion: $v, completedAt: $t}}')" >/dev/null 2>&1
[ "$NF" = 0 ]
