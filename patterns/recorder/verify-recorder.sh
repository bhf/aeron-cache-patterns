#!/usr/bin/env bash
# Change caches through the HTTP gateway, and check that the recorder stored exactly those changes in Postgres.
#
# Run via `make verify`: common/smoke.sh forwards the ports, then runs this with:
#   BASE   the cache's HTTP gateway
#   BASE2  the recorder's REST API
set -euo pipefail

CACHE_API="${BASE:?run via make verify}/api/v1/cache"
RECORDER="${BASE2:?run via make verify}"
NAMESPACE="${NAMESPACE:-aeroncache-patterns}"
RUN="$(date +%s)"

fail() { echo "RECORDER VERIFY FAILED: $*" >&2; exit 1; }
request() { curl --fail --silent --show-error --max-time 20 -H 'Content-Type: application/json' "$@"; }
# Fails if the cache exists, such as from an earlier run. If it failed for another reason, the next put does too.
create_cache() { request -X PUT "$CACHE_API/$1" >/dev/null 2>&1 || true; }
put() { request -X POST "$CACHE_API/$1" -d "{\"key\": \"$2\", \"value\": \"$3\"}" >/dev/null || fail "putting $2"; }
remove() { request -X DELETE "$CACHE_API/$1/$2" >/dev/null || fail "removing $2"; }
sql() { kubectl exec -n "$NAMESPACE" aeron-cache-recorder-postgres-0 -- psql -U recorder recordings -Atc "$1"; }

# expect <what> <expected> <sql>: wait until the query returns what is expected.
expect() {
  local actual=
  for _ in $(seq 30); do
    actual=$(sql "$3" 2>&1) || true
    [[ "$actual" != "$2" ]] || return 0
    sleep 1
  done
  fail "$1: expected '$2', got '$actual'"
}

# Events for one key, in order, such as "ADD_ITEM=1 REMOVE_ITEM=".
events_for() {
  echo "SELECT string_agg(event_type || '=' || coalesce(item_value, ''), ' ' ORDER BY seq)
        FROM recording_events WHERE recording_id = '$1' AND item_key = '$2'"
}
connections() { echo "SELECT count(*) FROM recording_events WHERE recording_id = '$1' AND event_type = 'CONNECTED'"; }

echo "==> The recorder is ready"
request --retry 20 --retry-delay 2 --retry-all-errors "$RECORDER/readyz" >/dev/null || fail "the recorder is not ready"
AUDIT=$(sql "SELECT id FROM recordings WHERE name = 'orders-audit'")
[[ -n "$AUDIT" ]] || fail "the recording from the config file does not exist"
expect "orders-audit connected" t "SELECT count(*) > 0 FROM recording_events WHERE recording_id = '$AUDIT' AND event_type = 'CONNECTED'"

echo "==> Changes to 'orders' are recorded once each, in order"
create_cache orders
put orders "item-$RUN" new
put orders "item-$RUN" shipped
remove orders "item-$RUN"
expect "changes to orders" "ADD_ITEM=new ADD_ITEM=shipped REMOVE_ITEM=" "$(events_for "$AUDIT" "item-$RUN")"

echo "==> A recording can be started and stopped over the REST API"
create_cache positions
SESSION=$(request -X POST "$RECORDER/api/v1/recordings" -d "{
  \"name\": \"positions-$RUN\",
  \"labels\": {\"purpose\": \"debugging\"},
  \"cacheIds\": [\"positions\"],
  \"wsUrl\": \"ws://aeroncache-ws:7071\"
}" | jq -r .id)
expect "positions-$RUN connected" 1 "$(connections "$SESSION")"
sleep 2 # The gateway may still be registering the subscription.
put positions "during-$RUN" 1
expect "change during the recording" "ADD_ITEM=1" "$(events_for "$SESSION" "during-$RUN")"
request -X POST "$RECORDER/api/v1/recordings/$SESSION/stop" >/dev/null || fail "stopping the recording"
put positions "after-$RUN" 1
sleep 2
expect "change after stopping" "" "$(events_for "$SESSION" "after-$RUN")"

echo "==> The recording resumes after the recorder restarts"
BEFORE=$(sql "$(connections "$AUDIT")")
kubectl rollout restart -n "$NAMESPACE" deployment/aeron-cache-recorder >/dev/null
kubectl rollout status -n "$NAMESPACE" deployment/aeron-cache-recorder --timeout=120s >/dev/null
expect "orders-audit reconnected" $((BEFORE + 1)) "$(connections "$AUDIT")"
sleep 2
put orders "restarted-$RUN" 1
expect "change after the restart" "ADD_ITEM=1" "$(events_for "$AUDIT" "restarted-$RUN")"

echo "==> Recorded in this run:"
sql "SELECT r.name, e.seq, e.event_type, e.item_key, e.item_value FROM recording_events e
     JOIN recordings r ON r.id = e.recording_id WHERE e.item_key LIKE '%-$RUN' ORDER BY r.name, e.seq" | sed 's/^/    /'
echo "==> RECORDER PASSED"
