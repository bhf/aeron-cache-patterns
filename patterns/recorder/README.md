# recorder

> Record every change to a cache into Postgres with the **Aeron Cache Recorder**, for auditing, debugging or later replay.

## Overview

The [Aeron Cache Recorder](https://github.com/bhf/aeron-cache-recorder) subscribes to caches and stores each update it
receives as a row in Postgres. A cache only knows its current values. The recording shows how they got there: every
value a key has had, in what order, and when.

Recordings are declared in the recorder's config, or started and stopped over its REST API. This pattern does both:

- `orders-audit` comes from the config. It records the cache `orders` for as long as the recorder is deployed.
- `make verify` starts a short one over the REST API, for the cache `positions`, and stops it again.

The recorder only stores changes made while it is connected. It does not copy what was already in the cache, so to keep
a second cache in sync use [`bridge-replication`](../bridge-replication/README.md) instead.

## Architecture

```mermaid
flowchart LR
  you(["you / make verify"]) -->|"write (REST)"| http["aeroncache-http<br/>:7070"]
  http --> cache["aeroncache-cluster<br/>or aeroncache-ephemeral"]
  cache --> ws["aeroncache-ws<br/>:7071"]
  ws ==>|"updates (WebSocket)"| rec["aeron-cache-recorder<br/>REST API :8080"]
  rec ==>|"batched inserts"| pg[("Postgres")]
  you -->|"start / stop recordings"| rec
  you -->|"query (SQL)"| pg
```

| Release | Chart | Role |
| --- | --- | --- |
| `aeroncache-cluster` or `aeroncache-ephemeral` | same name | the cache, chosen by `CACHE_TYPE` |
| `aeroncache-http` | `aeroncache-http` | HTTP gateway, where changes are made |
| `aeroncache-ws` | `aeroncache-ws` | WebSocket gateway, which the recorder subscribes to |
| `aeron-cache-recorder` | `aeron-cache-recorder` (local) | the recorder and its Postgres |

## Prerequisites

- A local Kubernetes cluster via **minikube** (the default). See the [repo README](../../README.md).
- `kubectl`, `helm`, `curl`, `jq`. Run `make doctor` from the repo root to check.

## Run

```bash
make up                        # clustered cache (default)
make up CACHE_TYPE=ephemeral   # or a single-node ephemeral one
make verify
```

## Verify

`make verify` ([verify-recorder.sh](verify-recorder.sh)) writes to the caches over HTTP and checks what arrives in
Postgres:

1. A key in `orders` is added, updated and removed. The recording has exactly those three events, in that order.
2. A recording started over the REST API stores a change to `positions`. Once stopped, it does not store the next one.
3. After the recorder restarts, `orders-audit` carries on in the same recording.

A healthy run ends with `RECORDER PASSED`.

## Looking at a recording

Print the latest events:

```bash
make events
```

Or query the database, for example for the history of one key:

```bash
kubectl exec -it -n aeroncache-patterns aeron-cache-recorder-postgres-0 -- psql -U recorder recordings
```

```sql
SELECT e.received_at, e.event_type, e.item_value
FROM recording_events e JOIN recordings r ON r.id = e.recording_id
WHERE r.name = 'orders-audit' AND e.item_key = 'item-1'
ORDER BY e.seq;
```

Some rows are markers from the recorder itself. `DISCONNECTED` and `CONNECTED` show where changes may be missing, and
`DROPPED` shows that the database could not keep up.

## Starting a recording over the REST API

```bash
kubectl port-forward -n aeroncache-patterns svc/aeron-cache-recorder 8080:8080
```

```bash
curl -s -X POST localhost:8080/api/v1/recordings -H 'Content-Type: application/json' -d '{
  "name": "debug-session",
  "labels": {"purpose": "debugging"},
  "cacheIds": ["orders", "positions"],
  "wsUrl": "ws://aeroncache-ws:7071"
}'
```

The response has the recording's `id`. Use it to stop the recording, which keeps its events:

```bash
curl -s -X POST localhost:8080/api/v1/recordings/<id>/stop
```

`GET /api/v1/recordings` lists the recordings and whether each cache is connected. The API has no authentication, so do
not expose it outside the cluster.

## Configuration

Recordings for the config are in [`charts/aeron-cache-recorder/values.yaml`](charts/aeron-cache-recorder/values.yaml),
under `recordings`. The recorder creates each one the first time it sees its name. Changing one that exists has no
effect, so give it a new name.

The Postgres in this pattern is for demonstration: one instance, with its password in the chart's values. To use your
own, put its URL in a Secret under the key `url` and install the chart with:

```bash
--set postgres.enabled=false --set database.existingSecret=<secret>
```

`make verify` and `make events` only work with the Postgres in this pattern.

## Observability (optional)

```bash
make up OBSERVABILITY=true
make observability-grafana     # http://localhost:3000
```

The dashboard shows which caches are connected, the rate of events written, and any updates that were lost.

## Teardown

```bash
make down            # also deletes the recorded data
make cluster-down    # (optional) delete the whole cluster
```

## How it works

- **One replica, recreated.** Only one recorder can use a database at a time. The Deployment uses the `Recreate`
  strategy, so that an upgrade stops the old pod before it starts the new one.
- **Restarts leave a gap.** The recorder resumes its recordings when it starts, but changes made while it was down are
  not recorded. The new `CONNECTED` marker shows where that happened.
- **WebSocket or Aeron.** This pattern records over WebSocket. The recorder can also use the Aeron gateway, which needs
  a media driver next to it, as in [`bridge-replication`](../bridge-replication/README.md).
- **Ephemeral cache restarts.** After an ephemeral cache restarts, its gateway may not subscribe to it again. The
  recording then stays connected but receives nothing. To recover, restart the gateway:
  `kubectl rollout restart -n aeroncache-patterns statefulset/aeroncache-ws`.

## References

- Aeron Cache Recorder: https://github.com/bhf/aeron-cache-recorder
- Vendored from upstream charts: [aeron-cache/k8s/helm](https://github.com/bhf/aeron-cache/tree/main/k8s/helm) (pinned SHA in `charts/VENDOR.lock`)
- Aeron Cache site: https://aeron-cache.pages.dev
