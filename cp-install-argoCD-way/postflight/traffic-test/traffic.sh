#!/bin/sh
# Traffic test of the Control Plane. Read-only. Runs at the end of every sync of cp-postflight (PostSync), after the check Job and the test objects.
#   1 propagation  the TSB objects (Tenant, Workspace, Group) were applied to the Management Plane (sync status TSBApplySuccess)
#   2 backend      httpbin ready, with its sidecar
#   3 gateway      t2-gateway ready, the Certificate certs-aegle Ready, the Istio Gateway and VirtualService exist
#   4 traffic      curl --connect-to sends https://$TEST_HOST:$TEST_PORT$TEST_PATH to the gateway Service. Expect HTTP 200 from httpbin
# SECURITY: it never reads a Secret and never prints a value. The curl does not verify the test certificate (-k), it is self-signed.
set -u
D="$(mktemp -d)"; : > "$D/fail"; : > "$D/warn"
pass() { echo "PASS: $1"; }
warn() { echo "WARN: $1"; printf '%s\n' "$1" >> "$D/warn"; }
fail() { echo "FAIL: $1"; printf '%s\n' "$1" >> "$D/fail"; }
join() { tr '\n' '|' | sed 's/|$//'; }
for t in kubectl jq curl; do command -v "$t" >/dev/null 2>&1 || { echo "missing tool in image: $t"; exit 1; }; done
echo "traffic test $(date -u +%Y-%m-%dT%H:%M:%SZ) $TEST_HOST via $GATEWAY_NS/$GATEWAY_NAME"

# ---------- 1. propagation ----------
# The CP GitOps component sets a condition (type contains "Ready") on each TSB object. Its reason is TSBApplySuccess when the Management Plane took it
# (this is the SYNC STATUS column of kubectl get). One time budget for the three objects.
PSTART="$(date +%s)"
for o in tenants.tsb.tetrate.io/tetrate workspaces.tsb.tetrate.io/tier2-httpbin groups.gateway.tsb.tetrate.io/tier2-gg-httpbin; do
  ok=no; why="not found in $TSB_CONFIG_NS"
  while :; do
    if kubectl -n "$TSB_CONFIG_NS" get "$o" -o json > "$D/o.json" 2>"$D/o.err"; then
      reason="$(jq -r '(first(.status.conditions[]? | select((.type // "") | contains("Ready"))) // {}) | .reason // "none"' "$D/o.json")"
      if [ "$reason" = TSBApplySuccess ]; then ok=yes; break; fi
      msg="$(jq -r '(first(.status.conditions[]? | select((.type // "") | contains("Ready"))) // {}) | .message // ""' "$D/o.json" | head -c 200)"
      why="exists, sync status is '$reason' (not TSBApplySuccess) $msg. Is components.gitops.enabled true in the CP, and is the CP connected?"
    else why="cannot read: $(head -c 150 "$D/o.err" | tr '\n' ' ')"; fi
    [ $(( $(date +%s) - PSTART )) -ge "$PROPAGATION_TIMEOUT" ] && break
    sleep 5
  done
  if [ "$ok" = yes ]; then pass "propagation: $o applied to the Management Plane (TSBApplySuccess) after $(( $(date +%s) - PSTART ))s"
  else fail "propagation: $o $why (waited $(( $(date +%s) - PSTART ))s of ${PROPAGATION_TIMEOUT}s)"; fi
done

# ---------- 2. backend ----------
if kubectl -n "$APP_NS" get deploy "$APP_NAME" -o json > "$D/b.json" 2>/dev/null; then
  r="$(jq -r '.status.readyReplicas // 0' "$D/b.json")"; w="$(jq -r '.spec.replicas // 1' "$D/b.json")"
  if [ "$r" -ge "$w" ] && [ "$w" -gt 0 ]; then pass "backend: $APP_NS/$APP_NAME ready ($r/$w)"; else fail "backend: $APP_NS/$APP_NAME not ready ($r/$w ready)"; fi
else fail "backend: Deployment $APP_NS/$APP_NAME not found"; fi
kubectl -n "$APP_NS" get pods -l "app=$APP_NAME" -o json > "$D/bp.json" 2>/dev/null
nosc="$(jq -r '[.items[] | select(([.spec.containers[].name] | index("istio-proxy")) == null) | .metadata.name] | join(" ")' "$D/bp.json")"
if [ -z "$nosc" ] && [ "$(jq '.items | length' "$D/bp.json")" -gt 0 ]; then pass "backend: the pods have the istio-proxy sidecar"; else warn "backend: no istio-proxy sidecar in: ${nosc:-no pods}. The namespace label istio.io/rev must name a revision of the CP"; fi

# ---------- 3. gateway ----------
if kubectl -n "$GATEWAY_NS" get deploy "$GATEWAY_NAME" -o json > "$D/g.json" 2>/dev/null; then
  r="$(jq -r '.status.readyReplicas // 0' "$D/g.json")"; w="$(jq -r '.spec.replicas // 1' "$D/g.json")"
  if [ "$r" -ge "$w" ] && [ "$w" -gt 0 ]; then pass "gateway: $GATEWAY_NS/$GATEWAY_NAME ready ($r/$w)"; else fail "gateway: $GATEWAY_NS/$GATEWAY_NAME not ready ($r/$w ready)"; fi
else fail "gateway: Deployment $GATEWAY_NS/$GATEWAY_NAME not found (the install.tetrate.io Gateway was not reconciled)"; fi
c="$(kubectl -n "$GATEWAY_NS" get certificate certs-aegle -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
if [ "$c" = True ]; then pass "gateway: Certificate certs-aegle is Ready"; else fail "gateway: Certificate $GATEWAY_NS/certs-aegle is not Ready (status '${c:-missing}')"; fi
kubectl -n "$GATEWAY_NS" get gateways.networking.istio.io gwhttpbin-0 >/dev/null 2>&1 && pass "config: Istio Gateway $GATEWAY_NS/gwhttpbin-0 exists" || fail "config: Istio Gateway $GATEWAY_NS/gwhttpbin-0 not found"
kubectl -n "$APP_NS" get virtualservices.networking.istio.io tier2-vs-httpbin-0 >/dev/null 2>&1 && pass "config: VirtualService $APP_NS/tier2-vs-httpbin-0 exists" || fail "config: VirtualService $APP_NS/tier2-vs-httpbin-0 not found"

# ---------- 4. traffic ----------
# the Service port whose targetPort is the Gateway server port (the Service is made by the operator)
svcport="$(kubectl -n "$GATEWAY_NS" get svc "$GATEWAY_NAME" -o json 2>/dev/null | jq -r --argjson p "$TEST_PORT" '[.spec.ports[] | select(.targetPort == $p or .port == $p)][0].port // empty')"
if [ -z "$svcport" ]; then
  fail "traffic: Service $GATEWAY_NS/$GATEWAY_NAME has no port to $TEST_PORT (ports: $(kubectl -n "$GATEWAY_NS" get svc "$GATEWAY_NAME" -o json 2>/dev/null | jq -r '[.spec.ports[] | "\(.port)->\(.targetPort)"] | join(",")'))"
else
  start="$(date +%s)"; code=000; rc=0
  while :; do
    code="$(curl -sk --max-time 10 --connect-to "$TEST_HOST:$TEST_PORT:$GATEWAY_NAME.$GATEWAY_NS.svc.cluster.local:$svcport" \
      -o "$D/resp" -w '%{http_code}' "https://$TEST_HOST:$TEST_PORT$TEST_PATH" 2>"$D/curl.err")"; rc=$?
    if [ "$code" = 200 ] && grep -q '"headers"' "$D/resp"; then break; fi
    [ $(( $(date +%s) - start )) -ge "$TRAFFIC_TIMEOUT" ] && break
    sleep 5
  done
  if [ "$code" = 200 ] && grep -q '"headers"' "$D/resp"; then pass "traffic: https://$TEST_HOST:$TEST_PORT$TEST_PATH through $GATEWAY_NAME.$GATEWAY_NS:$svcport answered 200 from httpbin after $(( $(date +%s) - start ))s"
  else
    case "$code" in
      000) why="no answer (curl exit $rc: $(head -c 150 "$D/curl.err" | tr '\n' ' ')). The gateway has no listener or no certificate for this host" ;;
      404) why="the gateway answered 404: the VirtualService route did not reach the gateway proxy" ;;
      503) why="the gateway answered 503: no healthy upstream, check the httpbin pods and their sidecars" ;;
      *)   why="the gateway answered HTTP $code" ;;
    esac
    fail "traffic: https://$TEST_HOST:$TEST_PORT$TEST_PATH not 200 after ${TRAFFIC_TIMEOUT}s: $why"
  fi
fi

# ---------- result ----------
NF="$(wc -l < "$D/fail" | tr -d ' ')"; NW="$(wc -l < "$D/warn" | tr -d ' ')"
if [ "$NF" = 0 ]; then RESULT=pass; else RESULT=fail; fi
[ "$NF" = 0 ] || { echo "=== FAILED ($NF) ==="; sed 's/^/  - /' "$D/fail"; echo "=== end of failures ==="; }
echo "RESULT: $RESULT ($NF failures, $NW warnings)"
CM=cp-traffic-last
kubectl -n cp-postflight get configmap "$CM" >/dev/null 2>&1 || kubectl -n cp-postflight create configmap "$CM" >/dev/null 2>&1
kubectl -n cp-postflight patch configmap "$CM" --type merge -p "$(jq -nc \
  --arg r "$RESULT" --arg f "$(join < "$D/fail")" --arg w "$(join < "$D/warn")" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{data: {result: $r, failures: $f, warnings: $w, completedAt: $t}}')" >/dev/null 2>&1
[ "$NF" = 0 ]
