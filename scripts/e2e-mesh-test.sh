#!/usr/bin/env bash
# =============================================================================
# e2e-mesh-test.sh — end-to-end acceptance tests for the multi-cluster demo.
#
# Design under test:
#   frontend (client, SA frontend)  -> STAGING cluster
#   backend  (mesh-echo server)     -> PRODUCTION cluster ONLY
#   STRICT mTLS + AuthorizationPolicy (frontend SA only) + NetworkPolicy
#
# Assertions (any failure -> non-zero exit):
#   1. fleet mesh healthy on staging + production (TRAFFIC_DIRECTOR, ACTIVE)
#   2. frontend + backend pods Running/Ready
#   3. frontend -> backend returns HTTP 200 with JSON identifying
#      cluster=production  (deterministic cross-cluster proof: no backend
#      exists in staging)
#   4. frontend Envoy holds the backend endpoint inside the PRODUCTION pod
#      CIDR (10.10.72.0/21)
#   5. frontend Envoy outbound cluster uses an Istio mTLS transport socket
#   6. rogue service account receives 403 from backend
#   7. STRICT mTLS: an unmeshed client's connection is rejected (not 403)
#
# Usage: scripts/e2e-mesh-test.sh [--project cycleft-517515]
# =============================================================================
set -uo pipefail

PROJECT="cycleft-517515"
[[ "${1:-}" == "--project" && -n "${2:-}" ]] && PROJECT="$2"

STG_CTX="gke_${PROJECT}_us-central1-b_staging"
PRD_CTX="gke_${PROJECT}_us-central1-c_production"
PASS=0; FAIL=0

ok()   { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad()  { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

echo "== 1. Fleet mesh health (staging + production) =="
gcloud container fleet mesh describe --project "$PROJECT" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > /tmp/e2e-mesh-describe.txt
python3 - <<'PYEOF' > /tmp/e2e-mesh-state.txt
import re
text = open('/tmp/e2e-mesh-describe.txt').read()
body = text.split('membershipStates:', 1)[1]
for block in re.split(r'\n  projects/\d+/locations/us-central1/memberships/', body)[1:]:
    name = block.split(':')[0]
    impl = re.findall(r'implementation: (\S+)', block)
    active = 'ACTIVE' in re.findall(r'state: (\S+)', block)
    print(f"{name} {'TRAFFIC_DIRECTOR' if 'TRAFFIC_DIRECTOR' in impl else 'OTHER'} {'ACTIVE' if active else 'NOT-ACTIVE'}")
PYEOF
for C in staging production; do
  LINE=$(grep "^$C " /tmp/e2e-mesh-state.txt || echo "$C OTHER NOT-ACTIVE")
  if grep -q 'TRAFFIC_DIRECTOR ACTIVE' <<<"$LINE"; then
    ok "$C mesh: TRAFFIC_DIRECTOR ACTIVE"
  else
    bad "$C mesh: $LINE"
  fi
done

echo "== 2. Workload readiness =="
for SPEC in "$STG_CTX app=frontend mesh-demo" "$PRD_CTX app=backend mesh-demo"; do
  set -- $SPEC
  READY=$(kubectl --context "$1" get pod -n "$3" -l "$2" -o json 2>/dev/null \
    | python3 -c "import json,sys; ps=json.load(sys.stdin)['items']; print(sum(1 for p in ps if all(s['ready'] for s in p['status'].get('containerStatuses',[]))))")
  TOTAL=$(kubectl --context "$1" get pod -n "$3" -l "$2" -o json 2>/dev/null | python3 -c "import json,sys; print(len(json.load(sys.stdin)['items']))")
  [[ "$READY" -ge 1 && "$READY" == "$TOTAL" ]] && ok "$2 ready in $1 ($READY/$TOTAL)" || bad "$2 not ready in $1 ($READY/$TOTAL)"
done

echo "== 3. Cross-cluster request (staging frontend -> production backend) =="
FP=$(kubectl --context "$STG_CTX" get pod -n mesh-demo -l app=frontend -o jsonpath='{.items[0].metadata.name}')
RESP=$(kubectl --context "$STG_CTX" exec -n mesh-demo "$FP" -c mesh-echo -- \
  python -c "
import urllib.request, json
r = urllib.request.urlopen('http://backend.mesh-demo.svc.cluster.local:8080/hello', timeout=15)
print(r.status); print(r.read().decode())" 2>&1)
if grep -q '^200$' <<<"$RESP" && grep -q '"cluster": "production"' <<<"$RESP"; then
  ok "frontend received 200 from cluster=production (cross-cluster)"
  grep '"cluster"' <<<"$RESP" | head -1 | sed 's/^/         /'
else
  bad "frontend did not receive a production response: $(head -2 <<<"$RESP")"
fi

echo "== 4. Envoy endpoint is inside the production pod CIDR =="
EP=$(kubectl --context "$STG_CTX" exec -n mesh-demo "$FP" -c istio-proxy -- \
  pilot-agent request GET clusters 2>/dev/null | grep 'backend.mesh-demo.*cx_active::[1-9]' | head -1)
if grep -qE '10\.10\.7[2-9]\.[0-9]+:8080' <<<"$EP"; then
  ok "backend endpoint in production pod CIDR: $(grep -oE '10\.10\.7[2-9]\.[0-9]+:8080' <<<"$EP" | head -1)"
else
  bad "no production-CIDR endpoint: $EP"
fi

echo "== 5. mTLS transport on the outbound backend cluster =="
TDUMP=$(kubectl --context "$STG_CTX" exec -n mesh-demo "$FP" -c istio-proxy -- pilot-agent request GET config_dump 2>/dev/null)
MTLS=$(grep -c 'tlsMode-istio' <<<"$TDUMP")
SAN=$(grep -c 'spiffe://cluster.local/ns/mesh-demo/sa/' <<<"$TDUMP")
if [[ "$MTLS" -ge 1 && "$SAN" -ge 1 ]]; then
  ok "Istio mTLS transport + SPIFFE SAN validation present (tlsMode-istio x$MTLS)"
else
  bad "mTLS transport socket not found (tlsMode-istio=$MTLS, spiffe=$SAN)"
fi

echo "== 6. Rogue service account denied (403) =="
RP=$(kubectl --context "$PRD_CTX" get pod -n mesh-demo -l app=rogue-client -o jsonpath='{.items[0].metadata.name}')
RCODE=$(kubectl --context "$PRD_CTX" exec -n mesh-demo "$RP" -c mesh-echo -- \
  python -c "
import urllib.request, urllib.error
try:
    r = urllib.request.urlopen('http://backend.mesh-demo.svc.cluster.local:8080/hello', timeout=10)
    print(r.status)
except urllib.error.HTTPError as e:
    print(e.code)
except Exception as e:
    print('ERR', e)" 2>&1)
[[ "$RCODE" == "403" ]] && ok "rogue client received 403 (AuthorizationPolicy)" || bad "rogue client got: $RCODE (expected 403)"

echo "== 7. STRICT mTLS rejects unmeshed plaintext =="
BP_IP=$(kubectl --context "$PRD_CTX" get pod -n mesh-demo -l app=backend -o jsonpath='{.items[0].status.podIP}')
kubectl --context "$PRD_CTX" run plaintext-probe-$$ -n default \
  --image=curlimages/curl --restart=Never --command -- sleep 45 >/dev/null 2>&1
kubectl --context "$PRD_CTX" wait --for=condition=Ready pod/plaintext-probe-$$ -n default --timeout=90s >/dev/null 2>&1
PLAIN=$(kubectl --context "$PRD_CTX" exec plaintext-probe-$$ -n default -c curl --   curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$BP_IP:8080/hello" 2>/dev/null | grep -oE '^[0-9]{3}$' || echo "000")
kubectl --context "$PRD_CTX" delete pod plaintext-probe-$$ -n default --force --grace-period=0 >/dev/null 2>&1
# An unmeshed source is dropped at the pod-network boundary by the sidecar
# (connection reset / timeout), NOT answered with 403 — 403 would imply the
# mesh saw a valid request from an unauthorized identity.
if [[ "$PLAIN" == "000" || "$PLAIN" == "" ]]; then
  ok "unmeshed plaintext rejected (curl code: ${PLAIN:-000} — no HTTP response)"
elif [[ "$PLAIN" == "403" ]]; then
  bad "plaintext got 403 — STRICT mTLS not enforced as expected"
else
  bad "unexpected result for plaintext probe: $PLAIN"
fi

echo
echo "== RESULT: $PASS passed, $FAIL failed =="
[[ $FAIL -eq 0 ]] && exit 0 || exit 1
