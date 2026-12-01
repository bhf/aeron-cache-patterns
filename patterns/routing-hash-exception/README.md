# Routing: Hash with exceptions (HTTP)

> Hash the cache id across **N clustered shards** like [routing-hash-http](../routing-hash-http) — but
> **pin a named set of caches** (e.g. `quotes` and `trades`) to a **single ephemeral instance**,
> bypassing the hash.

## Overview

[routing-hash-http](../routing-hash-http) sends **every** cache id through one rule —
`shard = crc32(cacheId) % N` — so you never enumerate ids, but you also cannot treat any id specially.
Real systems often need exactly that: most caches are interchangeable and belong on the general-purpose
clustered tier, but a few **named** caches want a different home — a throwaway ephemeral instance for
hot, regenerable data (market `quotes`, `trades`) that you never want to pay RAFT replication for.

This pattern keeps the hash for the common case and adds a small **exception list** at the edge:

```
cacheId in {quotes, trades}   ->   aeroncache-http-ephemeral      (the one ephemeral instance)
otherwise                     ->   crc32(cacheId) % N  ->  aeroncache-http-<shard>  (clustered shard)
```

The pinned ids **share one ephemeral instance** — pin as many as you like, they all land on the same
gateway + backend. Everything else still hashes deterministically across the `N` clustered shards with
no per-id config. The chosen target comes back in the **`X-Aeroncache-Shard`** response header: a
number (`0`, `1`, …) for a hashed id, and the **id itself** (`quotes`, `trades`) for a pinned one, so
you can see at a glance which path a request took.

> **Why one ephemeral instance, not one per id.** The pin targets a shared gateway Service, not a
> per-id name, so `quotes` and `trades` (and any others) coexist in the same single-node ephemeral
> backend. That is the usual shape — a small "special" tier beside the hashed cluster tier — and it
> keeps the pod count flat as you pin more ids.

## Architecture

```mermaid
flowchart LR
  client([Client])
  ingress["Ingress (ingress-nginx)<br/>server-snippet:<br/>if id in {quotes,trades} → ephemeral<br/>else shard = crc32(id) % 2"]
  client -->|"HTTP :80<br/>/api/v1/cache/&lt;id&gt;"| ingress
  subgraph s0["clustered shard 0"]
    http0["aeroncache-http-0 · :7070"]
    be0[("cluster 0 · RAFT")]
    http0 ==>|Aeron| be0
  end
  subgraph s1["clustered shard 1"]
    http1["aeroncache-http-1 · :7070"]
    be1[("cluster 1 · RAFT")]
    http1 ==>|Aeron| be1
  end
  subgraph ep["pinned (ephemeral)"]
    httpe["aeroncache-http-ephemeral · :7070"]
    bee[("ephemeral · SINGLE")]
    httpe ==>|Aeron| bee
  end
  ingress -->|"crc32(id)%2 == 0"| http0
  ingress -->|"== 1"| http1
  ingress -->|"id ∈ {quotes, trades}"| httpe
```

`N` clustered `(backend, http gateway)` shards run as in [routing-hash-http](../routing-hash-http)
(`N` = `SHARDS`, default **2**), plus **one** ephemeral `(backend, http gateway)` pair as in
[mixed-cache-types](../mixed-cache-types). The front door is the same first-party
[`common/aeroncache-hash-router`](../../common/aeroncache-hash-router) chart, deployed with
`exceptions.enabled=true`: its `server-snippet` checks the captured cache id against the pinned set
**before** hashing — a pinned id is proxied to the shared ephemeral gateway, everything else computes
`ngx.crc32_long(id) % shardCount` and proxies to the owning clustered gateway.

## Prerequisites

- A local Kubernetes cluster via **minikube** (the default) — see the [repo README](../../README.md).
- `kubectl`, `helm`, `curl`, `jq`. Run `make doctor` from the repo root. (`python3`, if present, is
  used by the verify for an independent hash cross-check; it is optional.)
- An **ingress-nginx controller with snippet annotations enabled** — `make up` installs the controller
  (`INGRESS=true` → [`common/ingress.sh`](../../common/ingress.sh)) **and** turns on snippet
  annotations (`ingress.sh allow-snippets`); you do not need to do either by hand.
- Headroom for `N` clustered backends + `N` gateways + one ephemeral pair. The default `SHARDS=2` is
  ~2×4 clustered pods + a light ephemeral pair — drop to `SHARDS=1` on a very small cluster (the hash
  then has a single clustered shard, but the exception divert still demonstrates).

## Run

From this directory:

```bash
make up                                    # ingress (+snippets) + 2 clustered shards + 1 ephemeral; quotes+trades pinned
make up SHARDS=3                           # three clustered shards instead of two
make up EXCEPTION_IDS="quotes trades fx"   # pin a different set of ids to the one ephemeral instance
make verify                                # prove hashed ids shard, and pinned ids divert (and bypass the hash)
```

To use kind instead (as CI does): add `CLUSTER=kind`.

## Verify

`make verify` ([verify-exception.sh](verify-exception.sh)) port-forwards the ingress controller, every
clustered gateway and the ephemeral gateway, then asserts:

**Hashed ids** (a spread that is not in the pinned set):

1. **Routed round-trip** — each writes and reads back through the ingress; the header names a
   **numeric** shard.
2. **Deterministic sharding** — found on **exactly one** clustered gateway, the shard the header named
   (not round-robin, and **not** on the ephemeral instance).
3. **Non-degenerate** — the hashed ids touch at least two distinct clustered shards.
4. **Hash match** *(if `python3`)* — the shard equals `crc32(id) % N` computed independently.

**Pinned ids** (`quotes`, `trades`):

5. **Routed round-trip** — write/read through the ingress works, and the header is the **id itself**
   (`quotes`), not a number.
6. **Diverted** — found on the **ephemeral** gateway directly.
7. **Override proved** — **absent from every clustered gateway**, including shard `crc32(id) % N` —
   the shard the hash *would* have chosen. This is the assertion that separates a real exception from
   an ordinary hash landing.

A healthy run ends with `HASH-EXCEPTION VERIFY PASSED`.

### Try it by hand

```bash
kubectl port-forward -n ingress-nginx svc/ingress-nginx-controller 8080:80
# a pinned id -> the ephemeral instance (header: X-Aeroncache-Shard: quotes)
curl -X PUT  localhost:8080/api/v1/cache/quotes
curl -X POST localhost:8080/api/v1/cache/quotes -H 'Content-Type: application/json' -d '{"key":"k","value":"v"}'
curl -i      localhost:8080/api/v1/cache/quotes/k      # -> v, header: X-Aeroncache-Shard: quotes
# any other id -> a clustered shard by hash (header: X-Aeroncache-Shard: 0 or 1)
curl -X PUT  localhost:8080/api/v1/cache/orders
curl -i      localhost:8080/api/v1/cache/orders/k      # header: X-Aeroncache-Shard: 1
```

## How it works

- **Two tiers, one front door.** The deploy is the [routing-hash-http](../routing-hash-http) clustered
  fan-out sized at `SHARDS`, plus one ephemeral `(backend, gateway)` pair from
  [mixed-cache-types](../mixed-cache-types) named `aeroncache-ephemeral` / `aeroncache-http-ephemeral`.
  Release-aware charts keep the releases from colliding.
- **The exception lives in the edge.** The shared
  [`common/aeroncache-hash-router`](../../common/aeroncache-hash-router) chart gained an `exceptions`
  block (off by default, so the other routing-hash patterns are unchanged). With
  `exceptions.enabled=true` the snippet builds a small Lua set of the pinned ids; a captured id in that
  set is proxied to `exceptions.release` (the ephemeral gateway) and the chosen upstream is stashed in
  `ngx.ctx`, so the pinned list is defined in exactly one place. Any other id falls through to the
  usual `crc32_long(id) % shardCount` and `aeroncache-http-<shard>`.
- **The header tells you the path.** `X-Aeroncache-Shard` is a number for a hashed id and the id for a
  pinned one — handy for the verify and for `curl -i` by hand.
- **Snippets must be allowed.** As in [routing-hash-http](../routing-hash-http), the hashing/exception
  logic is an nginx `server-snippet`, which ingress-nginx ignores unless
  [`common/ingress.sh allow-snippets`](../../common/ingress.sh) has run; `make up` and CI
  ([prereqs.sh](prereqs.sh)) both call it, so local and CI never drift.

## Teardown

```bash
make down            # uninstall the hash-router + every backend/gateway release in the namespace
make cluster-down    # (optional) delete the whole cluster
```

## References

- Base pattern (hash only, no exceptions): [routing-hash-http](../routing-hash-http)
- Mixed clustered + ephemeral side by side: [mixed-cache-types](../mixed-cache-types)
- Static-map sibling (explicit id → instance): [routing-http](../routing-http)
- Front-door chart: [`common/aeroncache-hash-router`](../../common/aeroncache-hash-router) · controller installer: [`common/ingress.sh`](../../common/ingress.sh)
- Vendored from upstream charts: [aeron-cache/k8s/helm](https://github.com/bhf/aeron-cache/tree/main/k8s/helm) (pinned SHA in `charts/VENDOR.lock`)
- Aeron Cache site: https://aeron-cache.pages.dev
