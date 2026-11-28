# Mixed-cache + UI (hash sharding across cache types)

> **Shards of different kinds behind one front door.** Keyed operations **hash on the cache id** to
> the shard that owns them; cross-cache operations **fan out** across every shard — and the shards are
> a **mix of ephemeral and clustered backends**, so a cache id routes to a durable cluster or a
> throwaway node without the caller (or the UI) ever knowing which.

## Overview

The [multi-cache-ui](../multi-cache-ui) pattern puts one Ingress and one UI in front of `N` cache
shards that are **all the same type** (`CACHE_TYPE=ephemeral` *or* `clustered`). This pattern keeps
that whole stack — the hash-router Ingress, the `aeroncache-http-fanout` aggregator, the Next.js UI on
a single API base — but makes the shards **heterogeneous**: some shards are ephemeral SINGLE-mode
nodes (cheap, scratch, disposable), others are clustered RAFT clusters (durable, consensus-backed).

This is the tiered-storage story. Different caches have different durability needs — a session scratch
pad can live on an ephemeral node, while a reference dataset belongs on a cluster — but the client
shouldn't have to care, and the operator shouldn't have to run two separate stacks with two UIs. Here:

- **Keyed, per-cache operations** — create / put / get on `/api/v1/cache/<id>` — hash on the id to the
  shard that owns it. That shard might be ephemeral or clustered; the request is byte-identical either
  way. The caller never names a backend type.
- **Cross-cache operations** — "list every cache", aggregate stats, snapshot info — fan out across
  **all** shards and merge, so the UI shows the whole deployment regardless of how mixed it is.

Because each shard's gateway is named `aeroncache-http-<shard>` **whatever backend sits behind it**,
the hash-router and the fan-out aggregator are **identical to multi-cache-ui** — they address shards by
number, not by type. The only thing that changes is which backend each shard's gateway connects to.

```mermaid
flowchart LR
  ui["UI · :3000<br/>(single AERON_CACHE_API)"]
  ingress["Ingress<br/>(ingress-nginx)"]
  shard["aeroncache-http-&lt;shard&gt;<br/>→ ephemeral OR clustered backend"]
  fanout["aeroncache-http-fanout · :7071<br/>scatter-gather EVERY shard"]
  ui -->|"server-side<br/>/api/v1/…"| ingress
  ingress -->|"keyed · /cache, /counters/&lt;id&gt;<br/>crc32(cacheId) % N"| shard
  ingress -->|"aggregate · /caches /stats /snapshot[-info] /multi/*"| fanout
```

## Architecture

The default mix is `CACHE_TYPES=ephemeral,clustered,ephemeral` — three shards, the middle one durable:

```mermaid
flowchart LR
  ui["UI · :3000<br/>(Next.js, AERON_CACHE_MULTI=true)"]
  ingress["Ingress (ingress-nginx)<br/>server-snippet:<br/>keyed → crc32(id) % 3<br/>aggregate/multi → fan-out"]
  fanout["aeroncache-http-fanout · :7071<br/>(scatter-gather)"]
  ui -->|"keyed + aggregate<br/>/api/v1/…"| ingress
  subgraph s0["shard 0 · ephemeral"]
    http0["aeroncache-http-0 · :7070"]
    be0[("aeroncache-ephemeral-0<br/>SINGLE")]
    http0 ==> be0
  end
  subgraph s1["shard 1 · clustered"]
    http1["aeroncache-http-1 · :7070"]
    be1[("aeroncache-cluster-1<br/>RAFT -0 · -1 · -2")]
    http1 ==> be1
  end
  subgraph s2["shard 2 · ephemeral"]
    http2["aeroncache-http-2 · :7070"]
    be2[("aeroncache-ephemeral-2<br/>SINGLE")]
    http2 ==> be2
  end
  ingress -->|"keyed: crc32(id)%3"| http0 & http1 & http2
  ingress -->|"aggregate / multi"| fanout
  fanout -.->|fan-out| http0 & http1 & http2
```

- **The shards** are `N` independent `(backend, http gateway)` pairs, one per entry in `CACHE_TYPES`.
  A `clustered` entry makes that shard a 3-node RAFT cluster (`aeroncache-cluster-<i>`, `NODES` to
  change the node count); an `ephemeral` entry makes it one SINGLE-mode pod
  (`aeroncache-ephemeral-<i>`). Either way the gateway is `aeroncache-http-<i>`.
- **The front door** is the first-party [`common/aeroncache-hash-router`](../../common/aeroncache-hash-router)
  chart in its **fan-out mode** (`fanout.enabled=true`) — exactly as in multi-cache-ui, with **no
  change** for the mixed backends. Its `server-snippet` captures the cache id from the keyed paths and
  `proxy_pass`es to `aeroncache-http-<crc32(id)%N>`, and sends the aggregate / `/multi/*` paths to the
  fan-out Service. Keyed responses carry the chosen shard in `X-Aeroncache-Shard`; aggregate responses
  carry `X-Aeroncache-Shard: fanout`.
- **The aggregator** is the upstream **`aeroncache-http-fanout`** chart: a stateless scatter-gather
  service that reads `GATEWAY_ADDRESSES` (every shard's gateway) and merges their `/caches`, `/stats`,
  `/snapshot-info`, … responses, plus the per-backend `/multi/*` variants. It talks HTTP to the
  gateways, so a shard's backend type is invisible to it.
- **The UI** is the upstream `aeroncache-ui-nextjs` with `AERON_CACHE_MULTI=true`, so its snapshot /
  info views use the `/api/v1/multi/...` endpoints and render **one result per backend**. Its
  `AERON_CACHE_API` is fetched server-side from the UI pod, so it targets the in-cluster ingress-nginx
  controller Service.

## How this differs from its neighbours

- [multi-cache-ui](../multi-cache-ui) — the same stack, but every shard is **one** chosen type. This
  pattern is that pattern with `CACHE_TYPE` replaced by a per-shard `CACHE_TYPES` list.
- [mixed-cache-types](../mixed-cache-types) — one clustered + one ephemeral cache **side by side**,
  each on its own gateway, **client picks the gateway**. No router, no fan-out, no UI: the client must
  know which cache is which. This pattern hides that choice behind the hash router and a single UI.

## Prerequisites

- A local Kubernetes cluster via **minikube** (the default) — see the [repo README](../../README.md).
- `kubectl`, `helm`, `curl`, `jq`. Run `make doctor` from the repo root. (`python3`, if present, is
  used by the verify for an independent hash cross-check; it is optional.)
- An **ingress-nginx controller with snippet annotations enabled** — `make up` installs the controller
  (`INGRESS=true` → [`common/ingress.sh`](../../common/ingress.sh)) **and** turns on snippet
  annotations (`ingress.sh allow-snippets`); you do not need to do either by hand.
- Headroom for the mix. The default `ephemeral,clustered,ephemeral` is ~10 pods (two 1-pod ephemeral
  backends + one 3-node cluster + three gateways + the fan-out + the UI). Each extra `clustered` entry
  adds two more pods (a cluster is three nodes vs an ephemeral's one). On a small cluster use a lighter
  mix, e.g. `CACHE_TYPES=ephemeral,clustered`.

## Run

From this directory:

```bash
make up                                            # ingress (+snippets) + the default mix + fan-out + router + UI
make up CACHE_TYPES=ephemeral,clustered            # one of each (2 shards, the lightest real mix)
make up CACHE_TYPES=clustered,ephemeral,clustered  # two durable shards, one scratch
make up NODES=5                                    # 5 RAFT nodes for every clustered shard
make verify                                        # prove hash sharding + mixed topology + fan-out + UI
```

The number of shards is the length of `CACHE_TYPES`; shard `i` gets the `i`-th type. To use kind
instead (as CI does): add `CLUSTER=kind`.

### Open the UI

```bash
kubectl port-forward -n aeroncache-patterns svc/aeroncache-ui-nextjs 3000:3000
# then browse http://localhost:3000 — the cache list is the fan-out union across every shard
# (ephemeral and clustered alike); creating/opening a cache keys to its owning shard.
```

## Verify

`make verify` ([verify-mixed-cache-ui.sh](verify-mixed-cache-ui.sh)) port-forwards the Ingress, every
gateway, the fan-out and the UI, writes a spread of cache ids **through the Ingress**, and asserts:

1. **Keyed hash routing** — each id writes and reads back through the Ingress; the Ingress reports the
   shard it picked (`X-Aeroncache-Shard`); reading each id **directly** from the `N` gateways finds it
   on **exactly one** — the shard the header named (rules out round-robin / a shared backend); the id
   set spans ≥ 2 shards; and (if `python3` is present) the owner equals `crc32(id) % N` computed
   independently. Each landing is printed with its shard's **backend type**, so you can see the same
   keyed path resolve to both ephemeral and clustered shards.
2. **Mixed topology** — for each shard, the backend actually deployed matches the type `CACHE_TYPES`
   named (a `StatefulSet aeroncache-cluster-<i>` for `clustered`, `aeroncache-ephemeral-<i>` for
   `ephemeral`, and **not** the other), and — when the mix really is mixed — at least one clustered
   **and** at least one ephemeral backend are present at once, behind the one router.
3. **Fan-out aggregation** — `GET /api/v1/caches` through the Ingress (→ fan-out) returns the **union**
   of every gateway's caches: it contains all the written ids, **none of which any single gateway holds
   alone** (they are sharded), so the union can only have come from aggregating ≥ 2 backends. And
   `GET /api/v1/multi/snapshot-info` returns **one entry per backend** (a list of length `N`).
4. **UI readiness** — the UI serves (`GET /` → 200).

A healthy run ends with `MIXED-CACHE-UI VERIFY PASSED`.

### Try it by hand

```bash
kubectl port-forward -n ingress-nginx svc/ingress-nginx-controller 8080:80
# keyed op — hashes to a shard (the header names it; that shard may be ephemeral or clustered):
curl -X PUT  localhost:8080/api/v1/cache/orders
curl -i      localhost:8080/api/v1/cache/orders/k      # -> X-Aeroncache-Shard: 2  (ephemeral)
curl -X PUT  localhost:8080/api/v1/cache/alpha         # a different id → likely a different shard
curl -i      localhost:8080/api/v1/cache/alpha/k       # -> X-Aeroncache-Shard: 1  (clustered)
# cross-cache op — fans out across every shard, mixed types included:
curl -i      localhost:8080/api/v1/caches              # -> union of all shards, X-Aeroncache-Shard: fanout
curl         localhost:8080/api/v1/multi/snapshot-info # -> one entry per backend
```

## Scope

This cut is **http + fan-out + UI**, exactly as [multi-cache-ui](../multi-cache-ui). The UI's
live-streaming views (ws/sse) are left at their localhost defaults and are **out of scope**: streaming
across a multi-cache deployment needs per-shard stream routing — see
[routing-hash-ws](../routing-hash-ws) / [routing-hash-sse](../routing-hash-sse). Everything this
pattern demonstrates (cache CRUD and the multi-cache snapshot / info views) is over http.

The mix is **fixed at deploy time**: `CACHE_TYPES` wires each shard's gateway to one backend. This is
not live migration of a cache id from an ephemeral shard to a clustered one — a cache id's durability
is decided by where its hash lands.

## Teardown

```bash
make down            # uninstall the UI + fan-out + hash-router + every shard release in the namespace
make cluster-down    # (optional) delete the whole cluster
```

(The snippet-annotation setting stays on the shared controller; it is harmless and only affects
Ingresses that carry a snippet.)

## How it works

- **Type lives only in the Makefile.** `CACHE_TYPES` is split per shard in `deploy`; a `clustered`
  entry installs `aeroncache-cluster-<i>` + its gateway wired to the RAFT peers, an `ephemeral` entry
  installs `aeroncache-ephemeral-<i>` + its gateway wired to the single node's Aeron endpoints. Both
  cases name the gateway `aeroncache-http-<i>`, so **nothing downstream of the gateway knows the type**.
- **Two routes, one base.** The UI points a single `AERON_CACHE_API` at the Ingress. The
  [`common/aeroncache-hash-router`](../../common/aeroncache-hash-router) snippet, in fan-out mode,
  splits that base: the aggregate / `/multi/*` paths go to the fan-out Service; the keyed
  `/cache/<id>…` and `/counters/<id>…` paths hash on the cache id (the snippet captures the id whether
  or not a `timed` / `increment` / `decrement` / `set` verb precedes it, so **every operation for an id
  hashes to the same shard**).
- **The aggregator is stateless.** `aeroncache-http-fanout` holds no cluster connection; it simply
  calls every gateway in `GATEWAY_ADDRESSES` over HTTP and merges. The Makefile builds that list from
  the pattern's own shard gateway Services — mixed backends and all.
- **Snippets must be allowed.** ingress-nginx disables snippet annotations by default (since v1.9);
  [`common/ingress.sh allow-snippets`](../../common/ingress.sh) enables them and restarts the
  controller. `make up` and CI ([prereqs.sh](prereqs.sh)) both call it, so local and CI never drift.
- **One local chart patch.** The upstream UI chart does not template `AERON_CACHE_MULTI` yet, so this
  pattern's vendored copy adds one optional ConfigMap key (`endpoints.multi`) — see
  [`charts/VENDOR.lock`](charts/VENDOR.lock). Everything else is stock upstream charts.

## References

- Same stack, single type: [multi-cache-ui](../multi-cache-ui)
- Mixed types without a router/UI: [mixed-cache-types](../mixed-cache-types)
- Front-door chart: [`common/aeroncache-hash-router`](../../common/aeroncache-hash-router) (fan-out mode)
- Building blocks: [multi-cache](../multi-cache) · [routing-hash-http](../routing-hash-http) · [full-stack](../full-stack)
- Streaming across shards: [routing-hash-ws](../routing-hash-ws) · [routing-hash-sse](../routing-hash-sse)
- Controller installer: [`common/ingress.sh`](../../common/ingress.sh)
- Vendored from upstream charts: [aeron-cache/k8s/helm](https://github.com/bhf/aeron-cache/tree/main/k8s/helm) (pinned SHA in `charts/VENDOR.lock`)
- Aeron Cache site: https://aeron-cache.pages.dev
