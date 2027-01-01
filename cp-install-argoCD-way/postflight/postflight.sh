#!/bin/sh
# Postflight check of the Control Plane. Read-only. It runs every hour (CronJob) and at every sync of the Application.
#   1 ControlPlane   phase INSTALLED, every component INSTALLED, the expected version
#   2 connections    connected to the Management Plane, connected to the telemetry store
#   3 workloads      every Deployment in istio-system is ready, no pod crash-looping, restarts counted (WARN)
#   4 eso            the ExternalSecrets of istio-system are synced (elastic-credentials)
# SECURITY: it never reads a Secret, never gets a Vault token and never prints a value. It reads status only.
# PASS / WARN / FAIL lines. The result goes to ConfigMap cp-postflight-last. Exit 1 on any FAIL.
set -u
NS="$CP_NAMESPACE"
D="$(mktemp -d)"; : > "$D/fail"; : > "$D/warn"
pass() { echo "PASS: $1"; }
warn() { echo "WARN: $1"; printf '%s\n' "$1" >> "$D/warn"; }
fail() { echo "FAIL: $1"; printf '%s\n' "$1" >> "$D/fail"; }
join() { tr '\n' '|' | sed 's/|$//'; }
for t in kubectl jq; do command -v "$t" >/dev/null 2>&1 || { echo "missing tool in image: $t"; exit 1; }; done
echo "postflight $(date -u +%Y-%m-%dT%H:%M:%SZ) expected version $EXPECTED_VERSION"

# ---------- 1. ControlPlane ----------
OAP_OFF=no
oapr="$(kubectl -n "$NS" get deploy "${OAP_DEPLOYMENT:-oap-deployment}" -o jsonpath='{.spec.replicas}' 2>/dev/null)"
[ "$oapr" = 0 ] && OAP_OFF=yes
if kubectl -n "$NS" get controlplane "$CP_NAME" -o json > "$D/cp.json" 2>"$D/cp.err"; then
  phase="$(jq -r '.status.phase // "unknown"' "$D/cp.json")"
  badlist="$(jq -r --arg off "$OAP_OFF" '[.status.components | paths(type == "object" and has("status")) as $p | {n: ($p | map(tostring) | join(".")), s: getpath($p).status} | select(.s != "INSTALLED") | select(($off == "yes" and (.n | test("^oap($|\\.)"))) | not) | "\(.n)=\(.s)"] | join(", ")' "$D/cp.json")"
  oapbad="$(jq -r '[.status.components | paths(type == "object" and has("status")) as $p | select(($p | map(tostring) | join(".")) | test("^oap($|\\.)")) | select(getpath($p).status != "INSTALLED")] | length' "$D/cp.json" 2>/dev/null)"
  if [ "$phase" = "INSTALLED" ]; then pass "controlplane: phase INSTALLED"
  elif [ "$OAP_OFF" = yes ] && [ -z "$badlist" ]; then warn "controlplane: phase is $phase, only because OAP is scaled to 0 (every other component is INSTALLED)"
  else fail "controlplane: phase is $phase$(jq -r '[.status.conditions[]? | select(.status != "True") | "\(.type)=\(.status) \(.message // .reason // "")"] | join("; ") | if . == "" then "" else " (" + .[0:300] + ")" end' "$D/cp.json")"; fi
  total="$(jq -r '[.status.components | .. | objects | select(has("status"))] | length' "$D/cp.json")"
  if [ "$OAP_OFF" = yes ] && [ "${oapbad:-0}" -gt 0 ] && [ -z "$badlist" ]; then warn "controlplane: OAP is not installed, ${OAP_DEPLOYMENT:-oap-deployment} is scaled to 0 (the other components are INSTALLED)"
  elif [ "$total" -gt 0 ] && [ -z "$badlist" ]; then pass "controlplane: all $total components INSTALLED"; else fail "controlplane: components not INSTALLED: ${badlist:-none reported} (of $total)"; fi
  # tsbVersion is missing from the status while the phase is FAILED: then the version of the wasmFetcher component says what runs
  ver="$(jq -r '.status.tsbVersion // (if .status.components.wasmFetcher.version then "v" + .status.components.wasmFetcher.version else "unknown" end)' "$D/cp.json")"
  if [ "$ver" = "v$EXPECTED_VERSION" ]; then pass "controlplane: version $ver"; else fail "controlplane: version is $ver, expected v$EXPECTED_VERSION"; fi
else
  fail "controlplane: cannot read $NS/$CP_NAME: $(head -c 200 "$D/cp.err" | tr '\n' ' ')"
fi

# ---------- 2. connections ----------
edge="$(jq -r '.status.components.xcp.edge.connected | if . == null then "unknown" else tostring end' "$D/cp.json" 2>/dev/null)"
if [ "$edge" = true ]; then pass "connection: the XCP edge is connected to the Management Plane"
else fail "connection: the XCP edge is not connected to the Management Plane (connected=$edge)"; fi
mpc="$(jq -r '.status.managementPlaneConnection.connected | if . == null then "unknown" else tostring end' "$D/cp.json" 2>/dev/null)"
if [ "$mpc" = true ]; then pass "connection: the CP is connected to the Management Plane"
elif [ "$OAP_OFF" = yes ] && [ "$edge" = true ]; then warn "connection: managementPlaneConnection is $mpc ($(jq -r '.status.managementPlaneConnection.errorMessage // ""' "$D/cp.json" 2>/dev/null | head -c 120)): $OAP_DEPLOYMENT is scaled to 0, and the XCP edge is connected"
else fail "connection: the CP is not connected to the Management Plane (connected=$mpc: $(jq -r '.status.managementPlaneConnection.errorMessage // ""' "$D/cp.json" 2>/dev/null | head -c 200))"; fi
tsc="$(jq -r '.status.telemetryStoreConnection.connected | if . == null then "unknown" else tostring end' "$D/cp.json" 2>/dev/null)"
if [ "$tsc" = true ]; then pass "connection: OAP is connected to the telemetry store"
elif [ "$OAP_OFF" = yes ]; then warn "connection: telemetry store not connected (connected=$tsc), $OAP_DEPLOYMENT is scaled to 0"
else fail "connection: OAP is not connected to the telemetry store (connected=$tsc)"; fi

# ---------- 3. workloads ----------
kubectl -n "$NS" get deploy -o json > "$D/deploy.json" 2>/dev/null
notready="$(jq -r '[.items[] | select((.status.readyReplicas // 0) < (.spec.replicas // 1)) | "\(.metadata.name)(\(.status.readyReplicas // 0)/\(.spec.replicas // 1) ready)"] | join(" ")' "$D/deploy.json")"
n="$(jq '.items | length' "$D/deploy.json")"
if [ "$n" -gt 0 ] && [ -z "$notready" ]; then pass "workloads: all $n Deployments ready in $NS"; else fail "workloads: not ready in $NS: ${notready:-no Deployments found}"; fi
kubectl -n "$NS" get pods -o json > "$D/pods.json" 2>/dev/null
crash="$(jq -r '[.items[] | .metadata.name as $p | (.status.containerStatuses // [])[] | select(.state.waiting.reason == "CrashLoopBackOff" or .state.waiting.reason == "ImagePullBackOff" or .state.waiting.reason == "ErrImagePull") | "\($p)/\(.name)(\(.state.waiting.reason))"] | unique | join(" ")' "$D/pods.json")"
if [ -z "$crash" ]; then pass "workloads: no pod crash-looping or failing to pull"; else fail "workloads: pods failing: $crash"; fi
restarts="$(jq -r --argjson m "$RESTART_WARN" '[.items[] | .metadata.name as $p | (.status.containerStatuses // [])[] | select(.restartCount > $m) | "\($p)(\(.restartCount))"] | join(" ")' "$D/pods.json")"
if [ -z "$restarts" ]; then pass "workloads: no container restarted more than $RESTART_WARN times"; else warn "workloads: many restarts: $restarts"; fi

# ---------- 4. eso ----------
kubectl -n "$NS" get externalsecret -o json > "$D/es.json" 2>/dev/null
notsync="$(jq -r '[.items[] | select(([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 0) | "\(.metadata.name)(\(([.status.conditions[]? | select(.type == "Ready")][0].message // "no Ready condition") | .[0:120]))"] | join(" ")' "$D/es.json")"
ne="$(jq '.items | length' "$D/es.json")"
if [ "$ne" -gt 0 ] && [ -z "$notsync" ]; then pass "eso: all $ne ExternalSecrets in $NS are synced"; else fail "eso: ExternalSecrets not synced in $NS: ${notsync:-none found}"; fi

# ---------- result ----------
NF="$(wc -l < "$D/fail" | tr -d ' ')"; NW="$(wc -l < "$D/warn" | tr -d ' ')"
if [ "$NF" = 0 ]; then RESULT=pass; else RESULT=fail; fi
[ "$NF" = 0 ] || { echo "=== FAILED ($NF) ==="; sed 's/^/  - /' "$D/fail"; echo "=== end of failures ==="; }
echo "RESULT: $RESULT ($NF failures, $NW warnings)"
CM=cp-postflight-last
kubectl -n cp-postflight get configmap "$CM" >/dev/null 2>&1 || kubectl -n cp-postflight create configmap "$CM" >/dev/null 2>&1
kubectl -n cp-postflight patch configmap "$CM" --type merge -p "$(jq -nc \
  --arg r "$RESULT" --arg f "$(join < "$D/fail")" --arg w "$(join < "$D/warn")" \
  --arg v "$EXPECTED_VERSION" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{data: {result: $r, failures: $f, warnings: $w, expectedVersion: $v, completedAt: $t}}')" >/dev/null 2>&1
[ "$NF" = 0 ] && exit 0
# the Job of a sync is followed by the traffic test (waves). It continues after a FAIL when CONTINUE_ON_FAIL is true. The result above stays fail.
if [ "${RUN_MODE:-}" = sync ] && [ "${CONTINUE_ON_FAIL:-false}" = true ]; then echo "CONTINUE_ON_FAIL=true: the sync goes on to the traffic test"; exit 0; fi
exit 1
