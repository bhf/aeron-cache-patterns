// Prove LOAD-BALANCED HYDRATION over SSE for the hydration-lb-sse pattern.
//
// A pool of N identical sse gateways (one aeroncache-sse StatefulSet at replicaCount=GATEWAYS) sits
// over one shared backend, each with the server-side near cache ON. This pattern primes EVERY gateway
// for the same cache, then load-balances hydrating SSE subscriptions across the pool with one Ingress.
// A hydrating subscribe — GET .../api/sse/v1/cache/hydrate/<id> — streams a point-in-time snapshot (one
// ADD_ITEM event per existing item) before the live stream; when the cache is warm the gateway serves
// that snapshot from its near cache and increments aeroncache_near_hydrations_served_total. (The
// non-hydrate /api/sse/v1/cache/<id> subscribe streams only future updates and does NOT hydrate.)
//
// SSE is read-only, so there is no bidi socket to write with: a single aeroncache-http interface is the
// writer this seeds through.
//
// This asserts:
//   1. Primed pool    — after priming each pod, every gateway lists the cache warm with its items.
//   2. Hydration      — M (= HYDRATIONS, default 3·N) hydrating SSE subscriptions opened THROUGH the
//                       ingress each receive the snapshot (ADD_ITEM events for the seeded keys).
//   3. Served by near — each gateway's own aeroncache_near_hydrations_served_total rises; the per-pod
//                       deltas sum to exactly M, so every hydration was served from a near cache (none
//                       fell through to the cluster).
//   4. Load-balanced  — those M hydrations landed on at least two distinct gateways (round-robin spread),
//                       not all on one.
//
// Run by `make verify` via common/smoke.sh (SMOKE_MODE=command). smoke.sh health-gates the pool Service;
// this script owns its own port-forwards (the ingress controller for subscriptions + the http writer for
// seeding + each pod for priming and metrics). Node 22+ (global fetch + web streams).
import { spawn, execSync } from 'node:child_process';

const NAMESPACE = process.env.NAMESPACE || 'aeroncache-patterns';
const CACHE_ID = process.env.CACHE_ID || 'hydration-lb-sse';
const SEED_ITEMS = Number(process.env.SEED_ITEMS || 6);
const ING_PORT = 18080;
const HTTP_PORT = 17070;
const POD_BASE = 17072;
const WARM_TIMEOUT_MS = Number(process.env.WARM_TIMEOUT_MS || 40000);

const fail = (m) => { console.error(`HYDRATION LB SSE VERIFY FAILED: ${m}`); process.exit(1); };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// --- port-forwards (owned by this script, like the ws hydration-lb verify) --
const forwards = [];
const portForward = (ns, target, mapping) => forwards.push(spawn('kubectl', ['port-forward', '-n', ns, target, mapping], { stdio: 'ignore' }));
const cleanup = () => { for (const p of forwards) { try { p.kill(); } catch {} } };
process.on('exit', cleanup);
process.on('SIGINT', () => { cleanup(); process.exit(1); });

function discoverPods() {
  const out = execSync(
    `kubectl get pods -n ${NAMESPACE} -l app.kubernetes.io/name=aeroncache-sse -o jsonpath='{.items[*].metadata.name}'`,
  ).toString().replace(/'/g, '').trim();
  const pods = out ? out.split(/\s+/).sort() : [];
  if (pods.length === 0) fail('no aeroncache-sse pods found — is the pattern deployed?');
  return pods;
}

// Open a hydrating SSE subscription and read it in the background. Returns a handle whose `.items`
// counts ADD_ITEM events seen so far; `.abort()` closes the stream. The connection stays open (SSE is a
// long-lived stream) until we abort it after snapshotting the counters.
async function openSse(url) {
  const ctl = new AbortController();
  const h = { items: 0, open: false, err: null, abort: () => { try { ctl.abort(); } catch {} } };
  const res = await fetch(url, { signal: ctl.signal, headers: { accept: 'text/event-stream' } }).catch((e) => { h.err = e; return null; });
  if (!res || !res.ok) { h.err = h.err || new Error(`HTTP ${res ? res.status : 'no response'}`); return h; }
  h.open = true;
  (async () => {
    try {
      const reader = res.body.getReader();
      const dec = new TextDecoder();
      let buf = '';
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        buf += dec.decode(value, { stream: true });
        // Count ADD_ITEM events as they stream in; keep only the last partial line in the buffer.
        let nl;
        while ((nl = buf.indexOf('\n')) >= 0) {
          const line = buf.slice(0, nl); buf = buf.slice(nl + 1);
          if (line.includes('"eventType":"ADD_ITEM"')) h.items += 1;
        }
      }
    } catch (e) { if (!ctl.signal.aborted) h.err = e; }
  })();
  return h;
}

// Sum of aeroncache_near_hydrations_served_total across label variants on pod i's /prometheus (0 if absent).
async function hydrationsServed(i) {
  const res = await fetch(`http://localhost:${POD_BASE + i}/prometheus`).catch(() => null);
  if (!res || !res.ok) return 0;
  const text = await res.text();
  let sum = 0;
  for (const line of text.split('\n')) {
    if (line.startsWith('#')) continue;
    if (line.startsWith('aeroncache_near_hydrations_served_total')) {
      const v = Number(line.trim().split(/\s+/).pop());
      if (!Number.isNaN(v)) sum += v;
    }
  }
  return sum;
}

// itemCount for CACHE_ID in pod i's warm-cache listing (0 if not warm / absent).
async function warmItemCount(i) {
  const res = await fetch(`http://localhost:${POD_BASE + i}/api/v1/near/caches`).catch(() => null);
  if (!res || !res.ok) return 0;
  const list = await res.json().catch(() => []);
  const hit = (Array.isArray(list) ? list : []).find((c) => c.cacheId === CACHE_ID);
  return hit ? Number(hit.itemCount || 0) : 0;
}

async function httpWrite(path, body) {
  const opts = { method: body ? 'POST' : 'PUT' };
  if (body) { opts.headers = { 'Content-Type': 'application/json' }; opts.body = JSON.stringify(body); }
  // Retry transient errors while the writer settles.
  for (let t = 0; t < 20; t++) {
    const res = await fetch(`http://localhost:${HTTP_PORT}${path}`, opts).catch(() => null);
    if (res && (res.ok || res.status === 400 || res.status === 409)) return res.status;
    await sleep(1500);
  }
  return 0;
}

const main = async () => {
  const pods = discoverPods();
  const N = pods.length;
  const M = Number(process.env.HYDRATIONS || 3 * N);
  console.log(`==> Pool of ${N} sse gateway(s): ${pods.join(', ')}`);

  console.log('==> Port-forwarding the ingress controller, the http writer and every pool pod');
  portForward('ingress-nginx', 'svc/ingress-nginx-controller', `${ING_PORT}:80`);
  portForward(NAMESPACE, 'svc/aeroncache-http', `${HTTP_PORT}:7070`);
  pods.forEach((p, i) => portForward(NAMESPACE, `pod/${p}`, `${POD_BASE + i}:7072`));
  await sleep(6000);

  // [seed] create the cache and write SEED_ITEMS items via the http writer (SSE cannot write).
  console.log(`==> Seeding '${CACHE_ID}' with ${SEED_ITEMS} item(s) via the http writer`);
  const created = await httpWrite(`/api/v1/cache/${CACHE_ID}`, null);
  if (!created) fail('could not create the cache via the http writer');
  for (let k = 0; k < SEED_ITEMS; k++) {
    const st = await httpWrite(`/api/v1/cache/${CACHE_ID}`, { key: `key${k}`, value: `val${k}` });
    if (!(st >= 200 && st < 300)) fail(`seed add key${k} failed (HTTP ${st})`);
  }

  // [1] prime every gateway, then wait until each lists the cache warm with all items.
  console.log(`==> Priming the near cache on all ${N} gateway(s)`);
  for (let i = 0; i < N; i++) {
    const r = await fetch(`http://localhost:${POD_BASE + i}/api/v1/near/cache/${CACHE_ID}`, { method: 'POST' }).catch(() => null);
    if (!r || !r.ok) fail(`prime ${pods[i]} failed (HTTP ${r ? r.status : 'no response'})`);
  }
  console.log(`==> Waiting up to ${WARM_TIMEOUT_MS / 1000}s for every gateway to be warm with ${SEED_ITEMS} item(s)`);
  const deadline = Date.now() + WARM_TIMEOUT_MS;
  let counts = [];
  while (Date.now() < deadline) {
    counts = await Promise.all(pods.map((_, i) => warmItemCount(i)));
    if (counts.every((c) => c >= SEED_ITEMS)) break;
    await sleep(2000);
  }
  if (!counts.every((c) => c >= SEED_ITEMS)) fail(`not every gateway warmed with ${SEED_ITEMS} items: ${JSON.stringify(Object.fromEntries(pods.map((p, i) => [p, counts[i]])))}`);
  console.log(`    warm: every gateway holds ${SEED_ITEMS} item(s) locally`);

  // [2]+[3] open M hydrating SSE subscriptions THROUGH THE INGRESS; each must receive its snapshot.
  const before = await Promise.all(pods.map((_, i) => hydrationsServed(i)));
  console.log(`==> Baseline hydrations_served per gateway: [${before.join(', ')}]`);
  console.log(`==> Opening ${M} hydrating SSE subscription(s) through the ingress (GET .../api/sse/v1/cache/hydrate/${CACHE_ID})`);
  const subs = [];
  for (let j = 0; j < M; j++) {
    subs.push(await openSse(`http://localhost:${ING_PORT}/api/sse/v1/cache/hydrate/${CACHE_ID}`));
    await sleep(250);
  }
  await sleep(3000);
  const failed = subs.filter((s) => s.err).length;
  if (failed > 0) fail(`${failed}/${M} subscriptions failed to connect (${subs.find((s) => s.err)?.err?.message || 'unknown'})`);
  const noSnapshot = subs.filter((s) => s.items < SEED_ITEMS).length;
  if (noSnapshot > 0) fail(`${noSnapshot}/${M} subscriptions did not receive the full ${SEED_ITEMS}-item hydration snapshot`);
  console.log(`    all ${M} subscriptions received their ${SEED_ITEMS}-item snapshot`);

  // [3] per-pod hydration deltas must sum to exactly M (all served from the near caches). Poll briefly
  // while the counters settle.
  let after = [], delta = [], total = 0;
  for (let t = 0; t < 8; t++) {
    after = await Promise.all(pods.map((_, i) => hydrationsServed(i)));
    delta = after.map((v, i) => v - before[i]);
    total = delta.reduce((a, c) => a + c, 0);
    if (total >= M) break;
    await sleep(1000);
  }
  subs.forEach((s) => s.abort());

  console.log('==> Hydrations served from each near cache (this run):');
  pods.forEach((p, i) => console.log(`      ${p}: ${delta[i]}`));
  console.log(`    total served from near caches: ${total} (expected ${M})`);
  if (total !== M) fail(`hydrations served from near caches = ${total}, expected exactly ${M} (some hydration may have missed the near cache)`);

  // [4] load-balanced: the M hydrations landed on at least two distinct gateways.
  const servedBy = delta.filter((d) => d > 0).length;
  if (N > 1 && servedBy < 2) fail(`all ${M} hydrations landed on one gateway — that is not load balancing`);
  console.log(`==> ${M} hydrations spread across ${servedBy} of ${N} gateway(s)`);

  console.log(`==> HYDRATION LB SSE VERIFY PASSED (${M} snapshots served from the near-cache pool, balanced across ${servedBy} gateway(s))`);
  process.exit(0);
};

main().catch((e) => fail(e?.message || String(e)));
