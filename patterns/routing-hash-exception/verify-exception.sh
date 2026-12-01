#!/usr/bin/env bash
# Prove HASH-WITH-EXCEPTIONS routing for the routing-hash-exception pattern.
#
# SHARDS clustered caches sit behind one Ingress whose nginx server-snippet computes
# shard = crc32(cacheId) % SHARDS and proxies to aeroncache-http-<shard> — EXCEPT for a pinned set of
# ids (EXCEPTION_IDS, e.g. quotes + trades), which bypass the hash and are all sent to a single
# ephemeral gateway (aeroncache-http-ephemeral). This script asserts, over a spread of hashed ids and
# the pinned ids:
#
#   Hashed ids (not pinned):
#     1. Routed round-trip — write+read THROUGH the ingress returns the right value, and the ingress
#        reports a NUMERIC shard in X-Aeroncache-Shard.
#     2. Deterministic sharding — the id is found on EXACTLY ONE clustered gateway, the one the header
#        named (not round-robin, not on the ephemeral instance).
#     3. Non-degenerate — the hashed ids touch at least two distinct clustered shards.
#     4. (if python3) Hash match — the shard equals crc32(id) % SHARDS computed independently.
#
#   Pinned ids (EXCEPTION_IDS):
#     5. Routed round-trip — write+read THROUGH the ingress returns the right value, and the header is
#        the ID ITSELF (e.g. "quotes"), not a number.
#     6. Diverted — the id is found on the EPHEMERAL gateway directly.
#     7. Override proved — the id is absent from EVERY clustered gateway, INCLUDING shard
#        crc32(id) % SHARDS (the one the hash would otherwise have chosen). This is what distinguishes
#        an exception from an ordinary hash landing.
#
# Run by `make verify` via common/smoke.sh (SMOKE_MODE=command), which first health-gates
# svc/aeroncache-http-0. This script does its own port-forwards: the ingress controller (front door),
# each clustered gateway, and the ephemeral gateway (for the landing/isolation checks).
set -euo pipefail

NAMESPACE="${NAMESPACE:-aeroncache-patterns}"
SHARDS="${SHARDS:-2}"
# shellcheck disable=SC2206
EXCEPTION_IDS_ARR=(${EXCEPTION_IDS:-quotes trades})

# Hashed (non-pinned) ids chosen to spread across the clustered shards. The checks never assume a
# specific landing — they discover each id's owner — but a fixed spread keeps the run reproducible and
# the non-degenerate check meaningful. (With SHARDS=2: alpha/orders/inventory->0, users/pricing->1.)
IDS=(users pricing alpha orders inventory)

ING_LOCAL=18080
ING="http://localhost:${ING_LOCAL}"
GW_BASE=17070          # clustered shard i is port-forwarded to GW_BASE+i
EP_LOCAL=17090         # the ephemeral gateway
EP="http://localhost:${EP_LOCAL}"
EP_SVC="svc/aeroncache-http-ephemeral"

fail() { echo "HASH-EXCEPTION VERIFY FAILED: $*" >&2; exit 1; }

PF_PIDS=()
cleanup() { for p in "${PF_PIDS[@]:-}"; do kill "$p" >/dev/null 2>&1 || true; done; }
trap cleanup EXIT

pf() { # pf <ns> <svc> <local:remote>
  kubectl port-forward -n "$1" "$2" "$3" >/dev/null 2>&1 &
  PF_PIDS+=($!)
}

gw_url() { echo "http://localhost:$(( GW_BASE + $1 ))"; }

echo "==> Port-forwarding the ingress controller, ${SHARDS} clustered gateways and the ephemeral gateway"
pf ingress-nginx svc/ingress-nginx-controller "${ING_LOCAL}:80"
for i in $(seq 0 $(( SHARDS - 1 ))); do
  pf "$NAMESPACE" "svc/aeroncache-http-${i}" "$(( GW_BASE + i )):7070"
done
pf "$NAMESPACE" "$EP_SVC" "${EP_LOCAL}:7070"
sleep 4

# Independent reference hash (only used to cross-check the snippet's maths).
expected_shard() { # expected_shard <id> -> shard, or empty if python3 is unavailable
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -c "import zlib,sys; print(zlib.crc32(sys.argv[1].encode()) % ${SHARDS})" "$1"
}

route_write() { # route_write <id> <value> ; retry so the ingress/backends have a moment to be reachable
  curl --fail --silent --show-error --retry 15 --retry-delay 3 --retry-connrefused \
    -X PUT "${ING}/api/v1/cache/$1" >/dev/null || fail "create '$1' via ingress"
  curl --fail --silent --show-error -X POST "${ING}/api/v1/cache/$1" \
    -H 'Content-Type: application/json' -d "{\"key\":\"testKey\",\"value\":\"$2\"}" >/dev/null \
    || fail "put '$1' via ingress"
}

# GET <id> through the ingress, echoing "<shard-header>|<body>".
routed_get() { # routed_get <id>
  local hdrs body shard
  hdrs=$(mktemp)
  body=$(curl --silent --show-error -D "$hdrs" -X GET "${ING}/api/v1/cache/$1/testKey" 2>/dev/null || true)
  shard=$(grep -i '^x-aeroncache-shard:' "$hdrs" | tr -d '\r' | awk '{print $2}')
  rm -f "$hdrs"
  echo "${shard}|${body}"
}

# GET <id> directly from a URL base, echoing the body (empty-ish on a 404).
direct_get() { # direct_get <base-url> <id>
  curl --silent --show-error -X GET "$1/api/v1/cache/$2/testKey" 2>/dev/null || true
}

is_pinned() { # is_pinned <id>
  local x; for x in "${EXCEPTION_IDS_ARR[@]}"; do [[ "$x" == "$1" ]] && return 0; done; return 1
}

distinct_shards=()
record_shard() { case " ${distinct_shards[*]:-} " in *" $1 "*) ;; *) distinct_shards+=("$1") ;; esac; }

# --- Hashed ids: ordinary crc32 % SHARDS sharding across the clustered gateways -----------------
echo "==> Writing ${#IDS[@]} hashed ids through the ingress and checking each one's shard"
for id in "${IDS[@]}"; do
  is_pinned "$id" && fail "test id '$id' is also in EXCEPTION_IDS — pick disjoint sets"
  val="val-${id}"
  route_write "$id" "$val"

  # [1] routed round-trip + the shard the ingress chose
  res=$(routed_get "$id")
  shard="${res%%|*}"; body="${res#*|}"
  [[ "$body" == *"$val"* ]] || fail "routed read of '$id' did not return '$val' (got: $body)"
  [[ "$shard" =~ ^[0-9]+$ ]] || fail "ingress did not report a numeric shard for hashed id '$id' (got '$shard')"
  (( shard >= 0 && shard < SHARDS )) || fail "'$id' routed to out-of-range shard $shard (SHARDS=$SHARDS)"

  # [2] deterministic sharding: present on exactly one clustered gateway, and it is the header's shard
  owners=()
  for s in $(seq 0 $(( SHARDS - 1 ))); do
    [[ "$(direct_get "$(gw_url "$s")" "$id")" == *"$val"* ]] && owners+=("$s")
  done
  [[ "${#owners[@]}" -eq 1 ]] || fail "'$id' found on ${#owners[@]} clustered gateways (${owners[*]:-none}) — expected exactly one"
  [[ "${owners[0]}" == "$shard" ]] || fail "'$id' lands on shard ${owners[0]} but ingress routed it to shard $shard"
  # and it must NOT have leaked to the ephemeral instance
  [[ "$(direct_get "$EP" "$id")" == *"$val"* ]] && fail "hashed id '$id' unexpectedly found on the ephemeral gateway"

  # [4] optional independent hash cross-check
  exp=$(expected_shard "$id")
  if [[ -n "$exp" ]]; then
    [[ "$shard" == "$exp" ]] || fail "'$id' routed to shard $shard but crc32 % $SHARDS = $exp"
    echo "    $id -> shard $shard (crc32 % $SHARDS = $exp) ✓"
  else
    echo "    $id -> shard $shard ✓"
  fi
  record_shard "$shard"
done

# [3] non-degenerate: the hashed set must touch more than one shard, or we have not shown hashing.
if [[ "$SHARDS" -gt 1 ]]; then
  [[ "${#distinct_shards[@]}" -ge 2 ]] \
    || fail "all hashed ids landed on one shard (${distinct_shards[*]}) — that is not hash distribution"
fi
echo "==> hashed ids spread across ${#distinct_shards[@]} distinct clustered shard(s): ${distinct_shards[*]}"

# --- Pinned ids: diverted to the one ephemeral instance, bypassing the hash ---------------------
echo "==> Writing ${#EXCEPTION_IDS_ARR[@]} pinned ids through the ingress and checking the override"
for id in "${EXCEPTION_IDS_ARR[@]}"; do
  val="val-${id}"
  route_write "$id" "$val"

  # [5] routed round-trip; the header is the ID itself, not a number
  res=$(routed_get "$id")
  shard="${res%%|*}"; body="${res#*|}"
  [[ "$body" == *"$val"* ]] || fail "routed read of pinned '$id' did not return '$val' (got: $body)"
  [[ "$shard" == "$id" ]] || fail "pinned '$id' header X-Aeroncache-Shard was '$shard', expected '$id'"

  # [6] diverted: found on the ephemeral gateway
  [[ "$(direct_get "$EP" "$id")" == *"$val"* ]] \
    || fail "pinned '$id' not found on the ephemeral gateway — divert did not take effect"

  # [7] override proved: absent from every clustered gateway, including the shard the hash would pick
  would=$(expected_shard "$id")   # may be empty without python3
  for s in $(seq 0 $(( SHARDS - 1 ))); do
    [[ "$(direct_get "$(gw_url "$s")" "$id")" == *"$val"* ]] \
      && fail "pinned '$id' leaked onto clustered shard $s — the hash was NOT bypassed"
  done
  if [[ -n "$would" ]]; then
    echo "    $id -> ephemeral (would have hashed to clustered shard $would — bypassed) ✓"
  else
    echo "    $id -> ephemeral (bypassed the hash) ✓"
  fi
done

echo "==> HASH-EXCEPTION VERIFY PASSED (hashed ids shard across ${SHARDS} clustered gateways; pinned ids ${EXCEPTION_IDS_ARR[*]} diverted to the ephemeral instance)"
