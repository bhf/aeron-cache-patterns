# bridge-replication

> Run the **Aeron Cache Bridge** as its own long-running pod and use it to continuously replicate a
> **clustered** cache into an **ephemeral** cache over Aeron — with the bridge's HTTP management API enabled.

## Overview

The [Aeron Cache Bridge](https://github.com/bhf/aeron-cache-bridge) connects to a gateway in front of
each cache, **subscribes** to a *source* cache (hydrate = replay its current contents, then follow the
live stream) and **mirrors** every change into a *target* cache. One bridge process can run many such
bridges; it is driven by a mounted `bridges.yaml`, by one-shot CLI runs, or by a REST API.

This pattern deploys it as a dedicated daemon doing **continuous** replication between two caches of
**different types**:

- a **clustered** (RAFT, multi-node) cache as the **source** — the system of record, and
- an **ephemeral** (SINGLE, single-node) cache as the **destination** — a disposable, fast-to-stand-up
  read replica kept live by the bridge.

Reach for this when you want a second cache (a different type, a different failure domain, a throwaway
copy for a migration or a read-side workload) kept **continuously in sync** with a primary — without the
primary knowing or caring that a replica exists. It is the moving-parts cousin of
[`mixed-cache-types`](../mixed-cache-types/README.md): that pattern stands a clustered and an ephemeral
cache *side by side*; this one **wires them together** with a live replication stream.

The bridge talks to the caches over the **Aeron transport** (SBE over Aeron/UDP), the same data path the
[`aeron-gateway`](../aeron-gateway/README.md) pattern exercises — so the whole replication stream travels
over Aeron, gateway to bridge to gateway.

## Architecture

Each cache gets **two** gateways: an **Aeron** gateway (the bridge's data path) and an **HTTP** gateway
(how you seed the source and read the destination — the Aeron path is UDP and can't be port-forwarded or
`curl`ed). The bridge pod runs the bridge container plus an **Aeron media-driver sidecar** (the bridge's
Rust Aeron client needs a local media driver; the production image does not embed one).

```mermaid
flowchart LR
  subgraph SRC["SOURCE — clustered (RAFT)"]
    cl["aeroncache-cluster<br/>(NODES-node RAFT)"]
    clg["aeroncache-gateway-src<br/>Aeron · :7075/:7076"]
    clh["aeroncache-http-src<br/>REST · :7070"]
    clg --- cl
    clh --- cl
  end
  subgraph DST["DESTINATION — ephemeral (SINGLE)"]
    ep["aeroncache-ephemeral<br/>(SINGLE, 1 pod)"]
    epg["aeroncache-gateway-dst<br/>Aeron · :7075/:7076"]
    eph["aeroncache-http-dst<br/>REST · :7070"]
    epg --- ep
    eph --- ep
  end
  subgraph BR["aeron-cache-bridge pod"]
    md["aeron-media-driver<br/>(sidecar, /dev/shm)"]
    br["aeron-cache-bridge<br/>serve · HTTP API :8080"]
    md -. CnC .- br
  end
  clg ==>|"subscribe + hydrate<br/>SBE / Aeron UDP"| br
  br ==>|"put_item / patch / delete<br/>SBE / Aeron UDP"| epg
  you(["you / make verify"]) -->|"seed (REST)"| clh
  you -->|"verify (REST)"| eph
  you -->|"GET /api/v1/bridges"| br
```

Flow: you write to the **source** through its HTTP gateway → the source Aeron gateway streams the change
→ the **bridge** receives it and writes it to the **destination** Aeron gateway → you read it back from
the **destination** HTTP gateway. Everything between the two gateways is Aeron.

Releases installed (one namespace):

| Release | Chart | Role |
| --- | --- | --- |
| `aeroncache-cluster` | `aeroncache-cluster` | source cache (RAFT, `NODES` nodes) |
| `aeroncache-gateway-src` | `aeroncache-gateway` | source Aeron gateway (bridge reads here) |
| `aeroncache-http-src` | `aeroncache-http` | source HTTP gateway (seed here) |
| `aeroncache-ephemeral` | `aeroncache-ephemeral` | destination cache (SINGLE) |
| `aeroncache-gateway-dst` | `aeroncache-gateway` | destination Aeron gateway (bridge writes here) |
| `aeroncache-http-dst` | `aeroncache-http` | destination HTTP gateway (verify here) |
| `aeron-cache-bridge` | `aeron-cache-bridge` (local) | the bridge daemon + media-driver sidecar |

## Prerequisites

- A local Kubernetes cluster via **minikube** (the default) — see the [repo README](../../README.md).
- `kubectl`, `helm`, `curl`, `jq`. Run `make doctor` from the repo root to check.

## Run

From this directory:

```bash
make up        # start the cluster, deploy the whole topology, wait for pods to be Ready
make verify    # seed the source, watch the key replicate to the destination over Aeron
```

- `make up NODES=5` — a 5-node RAFT source instead of 3.
- `make up CLUSTER=kind` — use kind (as CI does) instead of minikube.

`make up` deploys the backends and gateways first, **waits for both Aeron gateways to roll out**, and
only then starts the bridge — so the bridge connects to gateways that are already listening.

## Verify

`make verify` ([verify-bridge.sh](verify-bridge.sh)) proves replication end to end:

1. reads the bridge's HTTP API (`GET /api/v1/bridges`) and shows the bridge in its live state;
2. creates cache `orders` and puts a key on the **source** HTTP gateway;
3. polls the **destination** HTTP gateway until that key appears — it travelled source-gateway → bridge →
   destination-gateway entirely over Aeron;
4. **updates** the key and watches the update replicate too — proving it is a *continuous* stream, not a
   one-shot copy.

A healthy run ends with `BRIDGE REPLICATION PASSED`.

## Driving the bridge over its HTTP API

The headline deploy declares the bridge in the daemon's mounted `bridges.yaml`, so it auto-starts. The
**exact same replication** can be created at runtime over the bridge's REST API (`:8080`) instead — this
is what the management API is for (create / list / delete bridges, inspect state and metrics).

Boot the daemon with **no** configured bridge, then create one via the API:

```bash
# deploy the bridge with an empty config (everything else unchanged)
make up
helm upgrade --install -n aeroncache-patterns aeron-cache-bridge ./charts/aeron-cache-bridge \
  --set bridge.enabled=false \
  --set sourceGateway=aeroncache-gateway-src --set targetGateway=aeroncache-gateway-dst \
  --set image.repository=ghcr.io/bhf/aeron-cache-bridge --set image.tag=sha-0781910 \
  --set mediaDriver.image.repository=ghcr.io/bhf/aeroncache-media-driver --set mediaDriver.image.tag=0.0.49-SNAPSHOT

kubectl -n aeroncache-patterns port-forward svc/aeron-cache-bridge 8080:8080 &

# create the continuous clustered -> ephemeral bridge (same shape as the bridges.yaml entry)
curl -s -X POST localhost:8080/api/v1/bridges -H 'Content-Type: application/json' -d '{
  "name": "clustered-to-ephemeral",
  "kind": "cache",
  "mode": "continuous",
  "source": {
    "transport": { "type": "aeron", "media": "udp", "aeronDir": "/dev/shm/aeron", "host": "aeroncache-gateway-src" },
    "cacheId": "orders"
  },
  "target": {
    "transport": { "type": "aeron", "media": "udp", "aeronDir": "/dev/shm/aeron", "host": "aeroncache-gateway-dst" },
    "cacheId": "orders"
  }
}'          # -> {"id":"..."}

curl -s localhost:8080/api/v1/bridges | jq       # list bridges + state (…|hydrating|streaming)
curl -s localhost:8080/api/v1/bridges/<id> | jq  # one bridge's status + metrics
curl -s -X DELETE localhost:8080/api/v1/bridges/<id>   # stop + remove it
```

Config vs API is a choice of *who declares the bridge*, not a different mechanism — both produce the same
running bridge. Config is declarative and GitOps-friendly (the topology lives in Helm values); the API
suits dynamic, operator-driven, or short-lived bridges (and `mode: migrate` one-shots via
`POST /api/v1/migrations`). `GET /openapi.json` on the daemon serves the full schema.

## Observability (optional)

```bash
make up OBSERVABILITY=true     # deploy the pattern + Prometheus + Grafana
make observability-grafana     # port-forward Grafana -> http://localhost:3000
```

Prometheus auto-discovers the gateways' clustertools sidecars **and** the bridge pod (annotated to scrape
`:8080/metrics`). The starter dashboard (`dashboards/bridge-replication.json`) shows the gateways'
stream-update throughput and request rates — i.e. the replication traffic — plus scrape health and JVM
metrics; specialise it with the bridge's own counters to taste.

## Teardown

```bash
make down            # uninstall the pattern (and the observability stack, if installed)
make cluster-down    # (optional) delete the whole cluster
```

## How it works

- **One bridge, two gateways per cache.** The bridge speaks Aeron, so each cache needs an
  `aeroncache-gateway` (its SBE/Aeron interface, UDP `:7075` request / `:7076` response-control). Seeding
  and verifying go over REST, so each cache also gets an `aeroncache-http` gateway. The Aeron gateways
  use `control-mode=response`: the bridge dials **out** to each gateway and the gateway routes responses
  back to the bridge's own source address, so the bridge needs no inbound Service for its data path —
  only its `:8080` management Service.
- **Continuous mode.** The bridge `subscribe`s to the source with `hydrate = true`: the gateway replays
  the cache's current contents as `ADD_ITEM` events, then streams live changes. The bridge maps each
  event to the target — `ADD_ITEM → put_item`, `PATCH_ITEM → patch_item`, `REMOVE_ITEM → delete_item`,
  `CLEAR_CACHE → clear_cache`, `DELETE_CACHE → delete_cache`. (`mode: migrate` would additionally delete
  the source once drained; `one_shot` copies once and stops.)
- **The media-driver sidecar.** The bridge's Rust Aeron client needs a media driver running locally,
  reachable at `aeronDir` (a shared-memory CnC file) — it cannot use a remote driver over the network.
  The production bridge image does **not** launch one (only the project's e2e *test* image embeds an
  in-process driver), so this chart runs the shared `aeroncache-media-driver` as a **native sidecar**
  (an initContainer with `restartPolicy: Always`) sharing a `/dev/shm` `emptyDir` with the bridge. Its
  `startupProbe` gates the bridge on the driver's `cnc.dat`, so the client never races ahead of it. This
  mirrors how `aeroncache-gateway` runs its own external driver.
- **Default stream IDs.** The bridge addresses the gateway by a bare in-namespace Service DNS name; the
  UDP request/response ports and stream IDs come from the Aeron client's defaults, which match the
  `aeroncache-gateway` — the bridge's own `e2e-aeron` CI (which stands up *this repo's* `aeron-gateway`
  pattern) relies on exactly that.
- **Mixed types are incidental.** The bridge only ever talks to *gateways*, so the backend type behind
  each gateway is irrelevant to it — RAFT on one side and SINGLE on the other "just work". Point both
  endpoints at any pair of gateways to replicate between any two caches.

### Image pinning

The `aeroncache-*` charts pull the pinned release from GHCR (`versions.env` → `common/ghcr.mk`),
including the `aeroncache-media-driver` sidecar. The **bridge** image lives in a separate repo published
only by commit SHA (no `latest`/semver yet), so it is pinned independently in `versions.env`
(`BRIDGE_IMAGE` / `BRIDGE_TAG`) and the `aeron-cache-bridge` chart is **not** vendored (not in
`charts/VENDOR.lock`).

## References

- Aeron Cache Bridge: https://github.com/bhf/aeron-cache-bridge
- Sibling patterns: [`aeron-gateway`](../aeron-gateway/README.md) (the Aeron transport + media driver),
  [`mixed-cache-types`](../mixed-cache-types/README.md) (clustered + ephemeral side by side).
- Vendored from upstream charts: [aeron-cache/k8s/helm](https://github.com/bhf/aeron-cache/tree/main/k8s/helm) (pinned SHA in `charts/VENDOR.lock`)
- Aeron Cache site: https://aeron-cache.pages.dev
