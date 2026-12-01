{{/*
Chart name.
*/}}
{{- define "aeroncache-hash-router.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully qualified app name. If the release name already contains the chart name it is used as-is, so
installing under the release "aeroncache-hash-router" yields a clean resource name.
*/}}
{{- define "aeroncache-hash-router.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "aeroncache-hash-router.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "aeroncache-hash-router.labels" -}}
helm.sh/chart: {{ include "aeroncache-hash-router.chart" . }}
app.kubernetes.io/name: {{ include "aeroncache-hash-router.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: aeroncache
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
{{- with .Values.extraLabels }}
{{- toYaml . | nindent 0 }}
{{- end }}
{{- end }}

{{/*
The body of a hash-routing location: hash $cache_id (set by the enclosing location's named capture) to
a shard with the standard CRC-32 (ngx.crc32_long matches zlib / python zlib.crc32) modulo shardCount,
then proxy the ORIGINAL request URI to <release>-<shard>.<namespace>.svc:<port>. proxy_pass uses a
variable (the shard is only known per-request), which is why a resolver is required. Connection and any
interface-specific tuning (buffering, timeouts, Upgrade) are set by the caller, before this block.
When exceptions.enabled, a pinned id short-circuits the hash: it is routed to the single shared
exceptions.release gateway (e.g. the ephemeral instance) regardless of the hash, while $cache_shard
(the header) still shows the id itself so you can see which pinned cache was hit. The chosen upstream
is stashed in ngx.ctx by the first block and read out by the second, so the pinned id set lives in one
place. Call with a dict: (dict "release" <stem> "port" <port> "root" $).
*/}}
{{- define "aeroncache-hash-router.shardProxy" -}}
{{- $ := .root -}}
set_by_lua_block $cache_shard {
    local id = ngx.var.cache_id or ""
    {{- if $.Values.exceptions.enabled }}
    -- Pinned ids bypass the hash and ALL share one dedicated gateway (so you can send several named
    -- caches — e.g. quotes and trades — to the same ephemeral instance). The header keeps the id.
    local pinned = { {{ range $.Values.exceptions.ids }}["{{ . }}"] = true, {{ end }} }
    if pinned[id] then
        ngx.ctx.cache_upstream = "{{ $.Values.exceptions.release }}.{{ $.Values.namespace }}.svc.cluster.local:{{ $.Values.exceptions.port }}"
        return id
    end
    {{- end }}
    if id == "" then
        ngx.ctx.cache_upstream = "{{ .release }}-0.{{ $.Values.namespace }}.svc.cluster.local:{{ .port }}"
        return "0"
    end
    local shard = tostring(ngx.crc32_long(id) % {{ $.Values.shardCount }})
    ngx.ctx.cache_upstream = "{{ .release }}-" .. shard .. ".{{ $.Values.namespace }}.svc.cluster.local:{{ .port }}"
    return shard
}
set_by_lua_block $cache_upstream { return ngx.ctx.cache_upstream }
# Surface the chosen shard to the client (response) and the gateway (request) — handy for the verify
# and for `curl -i` by hand. `always` so it is set even on error responses.
add_header X-Aeroncache-Shard $cache_shard always;
proxy_set_header X-Aeroncache-Shard $cache_shard;
proxy_http_version 1.1;
proxy_set_header Host $host;
proxy_pass http://$cache_upstream$request_uri;
{{- end }}

{{/*
The nginx server-snippet that does the hash routing. It adds regex location(s) that capture the cache
id from the request path, hash it to a shard, and proxy to the gateway that owns that shard. A regex
location wins over ingress-nginx's own prefix "location /", so cache traffic is hashed while anything
else falls through to the default backend. Shapes per interface:
  http : one location  — /api/v1/cache/<id>            -> readRelease  (reads + writes)
  sse  : two locations — /api/sse/v1/cache/[hydrate/]<id> -> readRelease (sse, read-only), and
                         /api/v1/cache/<id>             -> writeRelease (the http writer on the SAME shard)
  ws   : two locations — /api/ws/v1/cache/<id>          -> readRelease (ws subscribe), and
                         /api/v1/cache/<id>             -> writeRelease (the http writer on the SAME shard)
Reads and writes for a given id hash identically, so they share one backend. The bidi ws endpoint
carries the id in the frame (not the path), so it is intentionally not routed here.
*/}}
{{- define "aeroncache-hash-router.serverSnippet" -}}
{{- $ := . -}}
{{- $read := dict "release" .Values.readRelease "port" .Values.readPort "root" $ -}}
{{- $write := dict "release" .Values.writeRelease "port" .Values.writePort "root" $ -}}
# --- aeroncache hash routing: shard = crc32(cacheId) % {{ .Values.shardCount }} ---
{{- if .Values.exceptions.enabled }}
# exception routing: pinned ids bypass the hash -> their own gateway: {{ join ", " .Values.exceptions.ids }}
{{- end }}
resolver {{ .Values.resolver }} valid=10s ipv6=off;
{{- if .Values.fanout.enabled }}
# fan-out mode (multi-cache UI). The UI drives one API base, so split it here:
#  * cross-cache AGGREGATE + /multi/* endpoints -> the fan-out aggregator (scatter-gather all gateways)
#  * keyed per-cache ops (/cache/<id>..., /counters/<id>...) -> hash on the cache id to the owning shard
# The aggregate paths are plural/dashed (caches, counters-caches, counters-stats) or verbs (snapshot,
# shutdown, multi/...), so they never collide with the singular keyed /cache/ and /counters/ prefixes.
location ~ ^/api/v1/(caches|counters-caches|stats|counters-stats|timers|aeron-counters|snapshot|shutdown|multi/) {
    proxy_set_header Connection "";
    set $fanout_upstream {{ .Values.fanout.release }}.{{ .Values.namespace }}.svc.cluster.local:{{ .Values.fanout.port }};
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    # Surface which backend served it (fanout) for parity with the keyed shard header.
    add_header X-Aeroncache-Shard "fanout" always;
    proxy_pass http://$fanout_upstream$request_uri;
}
# keyed cache ops. The id is the segment after /cache/, except /cache/timed/<id> where it follows the
# verb — capture both so every op for an id hashes to the SAME shard.
location ~ ^/api/v1/cache/(?:timed/)?(?<cache_id>[^/]+) {
    proxy_set_header Connection "";
    {{- include "aeroncache-hash-router.shardProxy" $read | nindent 4 }}
}
# keyed counter ops. Likewise the id follows /counters/, except the increment/decrement/set verbs.
location ~ ^/api/v1/counters/(?:increment/|decrement/|set/)?(?<cache_id>[^/]+) {
    proxy_set_header Connection "";
    {{- include "aeroncache-hash-router.shardProxy" $read | nindent 4 }}
}
{{- else if eq .Values.interface "http" }}
# http serves both reads and writes on /api/v1/cache/<id>.
location ~ ^/api/v1/cache/(?<cache_id>[^/]+) {
    proxy_set_header Connection "";
    {{- include "aeroncache-hash-router.shardProxy" $read | nindent 4 }}
}
{{- else if eq .Values.interface "sse" }}
# read: routed SSE subscribe/hydrate -> the sse gateway on the id's shard. SSE is a long-lived event
# stream, so nginx must not buffer it and must not time the upstream out.
location ~ ^/api/sse/v1/cache/(?:hydrate/)?(?<cache_id>[^/]+) {
    proxy_buffering off;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
    proxy_set_header Connection "";
    {{- include "aeroncache-hash-router.shardProxy" $read | nindent 4 }}
}
# write: SSE is read-only, so writes go to the http writer on the SAME shard.
location ~ ^/api/v1/cache/(?<cache_id>[^/]+) {
    proxy_set_header Connection "";
    {{- include "aeroncache-hash-router.shardProxy" $write | nindent 4 }}
}
{{- else if eq .Values.interface "ws" }}
# read: routed WS subscribe -> the ws gateway on the id's shard. Carry the upgrade through and keep the
# connection open for a quiet subscription.
location ~ ^/api/ws/v1/cache/(?<cache_id>[^/]+) {
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
    {{- include "aeroncache-hash-router.shardProxy" $read | nindent 4 }}
}
# write: the subscribe route is read-only, so writes go to the http writer on the SAME shard.
location ~ ^/api/v1/cache/(?<cache_id>[^/]+) {
    proxy_set_header Connection "";
    {{- include "aeroncache-hash-router.shardProxy" $write | nindent 4 }}
}
{{- else }}
{{- fail (printf "aeroncache-hash-router: interface must be http|sse|ws, got %q" .Values.interface) }}
{{- end }}
{{- end }}
