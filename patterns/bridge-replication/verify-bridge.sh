#!/usr/bin/env bash
# Verify the bridge-replication pattern end to end.
#
# The bridge continuously mirrors the SOURCE cache (clustered) into the DESTINATION cache (ephemeral)
# over Aeron. That data path is UDP and cannot be port-forwarded, so we prove it through the two HTTP
# gateways instead: seed a key via the SOURCE gateway and watch it appear at the DESTINATION gateway,
# having travelled source-gateway -> bridge -> destination-gateway entirely over Aeron. We also read
# the bridge's own HTTP management API to show the bridge in its live (streaming) state.
#
# Run via `make verify`: common/smoke.sh port-forwards both HTTP gateways and health-gates the source,
# then runs this in command mode with:
#   BASE   -> source HTTP gateway      (http://localhost:17070)  -- seed here
#   BASE2  -> destination HTTP gateway (http://localhost:17071)  -- verify here
# This script additionally port-forwards the bridge's management API (svc/aeron-cache-bridge:8080).
#
# Env:
#   NAMESPACE   k8s namespace (default aeroncache-patterns)
#   BASE/BASE2  injected by common/smoke.sh (see above)
set -euo pipefail

NAMESPACE="${NAMESPACE:-aeroncache-patterns}"
SRC="${BASE:?BASE (source HTTP gateway) not set — run via 'make verify'}"
DST="${BASE2:?BASE2 (destination HTTP gateway) not set — run via 'make verify'}"

BRIDGE_SVC="svc/aeron-cache-bridge"
BRIDGE_LOCAL="${BRIDGE_LOCAL:-18080}"
BRIDGE_PORT="${BRIDGE_PORT:-8080}"
BRIDGE="http://localhost:${BRIDGE_LOCAL}"

# Must match the cacheId the bridge is configured to replicate (charts/aeron-cache-bridge/values.yaml:
# bridgesConfig.bridges[0].{source,target}.cacheId).
CACHE="${CACHE:-orders}"
KEY="bridge-key"
VAL="replicated-$(date +%s)"
VAL2="updated-$(date +%s)"

fail() { echo "BRIDGE VERIFY FAILED: $*" >&2; exit 1; }

# Port-forward the bridge's management API (in addition to the two HTTP-gateway forwards smoke.sh set up).
PF_PID=""
cleanup() { [[ -n "$PF_PID" ]] && kill "$PF_PID" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "==> Port-forward bridge management API ${BRIDGE_SVC} ${BRIDGE_LOCAL}:${BRIDGE_PORT}"
kubectl port-forward -n "$NAMESPACE" "$BRIDGE_SVC" "${BRIDGE_LOCAL}:${BRIDGE_PORT}" >/dev/null 2>&1 &
PF_PID=$!
sleep 3

# --- 1. The bridge daemon is up and running our bridge ----------------------
echo "==> Bridge health (/healthz)"
curl --fail --silent --show-error --retry 10 --retry-delay 3 --retry-connrefused \
  "${BRIDGE}/healthz" >/dev/null || fail "bridge /healthz did not return 2xx"

echo "==> Bridges registered on the daemon (GET /api/v1/bridges):"
bridges_json=$(curl --fail --silent --show-error "${BRIDGE}/api/v1/bridges") || fail "GET /api/v1/bridges failed"
if command -v jq >/dev/null 2>&1; then echo "$bridges_json" | jq .; else echo "    $bridges_json"; fi
echo "$bridges_json" | grep -q 'clustered-to-ephemeral' \
  || fail "the 'clustered-to-ephemeral' bridge is not registered"
# A live bridge reaches 'streaming' after hydrate; warn (don't fail) if it is still coming up — the
# real proof is the data replicating below.
echo "$bridges_json" | grep -q 'streaming' \
  && echo "    bridge is STREAMING" \
  || echo "    note: bridge not yet 'streaming' (still hydrating/connecting?) — checking data anyway"

# --- 2. Destination gateway is ready ----------------------------------------
echo "==> Destination gateway readiness"
curl --fail --silent --show-error --retry 10 --retry-delay 3 --retry-connrefused \
  "${DST}/readiness/" >/dev/null || fail "destination gateway readiness did not return 2xx"

# --- 3. Seed the SOURCE cache (create + put) --------------------------------
echo "==> [source] create cache '${CACHE}'"
curl --fail --silent --show-error -X PUT "${SRC}/api/v1/cache/${CACHE}" >/dev/null \
  || fail "create source cache"

echo "==> [source] put ${KEY}=${VAL}"
curl --fail --silent --show-error -X POST "${SRC}/api/v1/cache/${CACHE}" \
  -H 'Content-Type: application/json' \
  -d "{\"key\": \"${KEY}\", \"value\": \"${VAL}\"}" >/dev/null || fail "put source item"

# --- 4. Watch it replicate to the DESTINATION over Aeron --------------------
echo "==> [destination] waiting for '${KEY}' to replicate (bridge: source-gw -> Aeron -> dest-gw)"
replicated=""
for i in $(seq 1 30); do
  resp=$(curl --silent --show-error -X GET "${DST}/api/v1/cache/${CACHE}/${KEY}" 2>/dev/null || true)
  if [[ "$resp" == *"${VAL}"* ]]; then replicated="yes"; echo "    replicated after ~$(( i * 2 ))s: ${resp}"; break; fi
  sleep 2
done
[[ -n "$replicated" ]] || fail "'${KEY}' did not replicate to the destination within ~60s (check: kubectl logs -n ${NAMESPACE} deploy/aeron-cache-bridge)"

# --- 5. Prove it is CONTINUOUS: a later update propagates too ----------------
echo "==> [source] update ${KEY}=${VAL2} (continuous stream, not a one-shot copy)"
curl --fail --silent --show-error -X POST "${SRC}/api/v1/cache/${CACHE}" \
  -H 'Content-Type: application/json' \
  -d "{\"key\": \"${KEY}\", \"value\": \"${VAL2}\"}" >/dev/null || fail "update source item"

echo "==> [destination] waiting for the update to replicate"
updated=""
for i in $(seq 1 30); do
  resp=$(curl --silent --show-error -X GET "${DST}/api/v1/cache/${CACHE}/${KEY}" 2>/dev/null || true)
  if [[ "$resp" == *"${VAL2}"* ]]; then updated="yes"; echo "    update replicated after ~$(( i * 2 ))s: ${resp}"; break; fi
  sleep 2
done
[[ -n "$updated" ]] || fail "the continuous update did not replicate within ~60s"

echo "==> BRIDGE REPLICATION PASSED (clustered source -> ephemeral destination, over Aeron)"
