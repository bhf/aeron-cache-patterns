# Pattern: routing-hash-exception
#
# Hash-route across N CLUSTERED cache shards, but PIN a set of named caches to a single EPHEMERAL
# instance. Most cache ids hash to a shard the usual way (routing-hash-http):
#   shard = crc32(cacheId) % SHARDS   ->   aeroncache-http-<shard>  (-> clustered backend <shard>)
# but any id in EXCEPTION_IDS bypasses the hash and is sent to the one ephemeral gateway instead:
#   cacheId in {quotes, trades}       ->   aeroncache-http-ephemeral (-> ephemeral backend)
# The hashing + the exception check both live in the shared common/aeroncache-hash-router Ingress
# server-snippet (exceptions.enabled=true), so the controller must allow snippet annotations
# (common/ingress.sh allow-snippets, done by `deploy` / CI prereqs.sh). Several named caches share the
# one ephemeral instance; the X-Aeroncache-Shard response header is the numeric shard for hashed ids
# and the id itself (e.g. "quotes") for pinned ones.
#
#   make up                                  # 2 clustered shards + 1 ephemeral, quotes+trades pinned
#   make up SHARDS=3                          # three clustered shards instead of two
#   make up EXCEPTION_IDS="quotes trades fx"  # pin a different set of ids to the ephemeral instance

PATTERN       := routing-hash-exception
NAMESPACE     ?= aeroncache-patterns
NODES         ?= 3
SHARDS        ?= 2
EXCEPTION_IDS ?= quotes trades
WAIT_TIMEOUT  ?= 900s

# The front door is a real Ingress, so `make up` must install an ingress-nginx controller first.
INGRESS       := true

# Verify runs in command mode: smoke.sh health-gates clustered shard 0's gateway, then
# verify-exception.sh proves hashed ids shard across the clustered gateways while the pinned ids are
# diverted to the ephemeral gateway (and are absent from the shard the hash would have chosen).
SMOKE_SERVICE := svc/aeroncache-http-0
SMOKE_PORT    := 7070
SMOKE_MODE    := command
SMOKE_CMD     := bash verify-exception.sh
export NODES SHARDS EXCEPTION_IDS

include ../../common/pattern.mk

# --- Guards (fail fast, before any helm runs) -------------------------------
ifeq ($(shell echo '$(NODES)' | grep -qE '^[1-9][0-9]*$$' && echo ok),)
  $(error NODES must be a positive integer (got '$(NODES)'))
endif
ifeq ($(shell echo '$(SHARDS)' | grep -qE '^[1-9][0-9]*$$' && echo ok),)
  $(error SHARDS must be a positive integer (got '$(SHARDS)'))
endif
ifeq ($(strip $(EXCEPTION_IDS)),)
  $(error EXCEPTION_IDS must name at least one cache id to pin to the ephemeral instance)
endif

# Shard indices 0 .. SHARDS-1 (the clustered backends/gateways).
SHARD_IDS := $(shell seq 0 $$(( $(SHARDS) - 1 )))

# The pinned ids as a Helm list literal: {quotes,trades}.
EXCEPTION_LIST := {$(shell echo '$(EXCEPTION_IDS)' | tr ' ' ',')}

BACKEND_GHCR := $(call ghcr_image,aeroncache-cluster,image) \
                $(call ghcr_image,aeroncache-http-clustertools,clustertools.image)
HTTP_GHCR    := $(call ghcr_image,aeroncache-http,image)
ROUTER_CHART := $(ROOT_DIR)/common/aeroncache-hash-router
INGRESS_SH   := $(ROOT_DIR)/common/ingress.sh

# Fixed release names for the single pinned ephemeral instance.
EP_BACKEND    := aeroncache-ephemeral
EP_GATEWAY    := aeroncache-http-ephemeral

.PHONY: deploy undeploy

deploy: ## Install SHARDS clustered shards + 1 ephemeral instance + the hash-router Ingress (pinned ids)
	@echo "Deploying routing-hash-exception: SHARDS=$(SHARDS) clustered + ephemeral, pinned='$(EXCEPTION_IDS)', NEAR_CACHE=$(NEAR_CACHE) into ns '$(NAMESPACE)'"
	@set -e; ns='$(NAMESPACE)'; \
	for i in $(SHARD_IDS); do \
	  echo "--- clustered shard $$i ---"; \
	  cl="aeroncache-cluster-$$i"; \
	  $(HELM) upgrade --install -n "$$ns" --create-namespace \
	    "$$cl" ./charts/aeroncache-cluster \
	    --set replicaCount=$(NODES) \
	    $(BACKEND_GHCR) $(ghcr_secret); \
	  addrs=""; sep=""; for n in $$(seq 0 $$(( $(NODES) - 1 ))); do \
	    addrs="$${addrs}$${sep}$${cl}-$${n}.$${cl}.$${ns}.svc.cluster.local"; sep='\,'; done; \
	  $(HELM) upgrade --install -n "$$ns" --create-namespace \
	    "aeroncache-http-$$i" ./charts/aeroncache-http -f values/aeroncache-http.yaml \
	    --set clusterAddresses="$$addrs" \
	    $(NEAR_FLAGS) $(AUTOSCALE_FLAGS) $(HTTP_GHCR) $(ghcr_secret); \
	done; \
	echo '--- ephemeral instance (pinned ids) ---'; \
	ephost="$(EP_BACKEND)-0.$(EP_BACKEND).$${ns}.svc.cluster.local"; \
	$(HELM) upgrade --install -n "$$ns" --create-namespace \
	  "$(EP_BACKEND)" ./charts/aeroncache-ephemeral \
	  --set cacheMode=SINGLE \
	  --set ephemeralResponseControlEndpoint="$$ephost:8076" \
	  $(BACKEND_GHCR) $(ghcr_secret); \
	$(HELM) upgrade --install -n "$$ns" --create-namespace \
	  "$(EP_GATEWAY)" ./charts/aeroncache-http -f values/aeroncache-http.yaml \
	  --set cacheMode=SINGLE \
	  --set clusterAddresses="$$ephost" \
	  --set ephemeralRequestEndpoint="$$ephost:8075" \
	  --set ephemeralResponseControlEndpoint="$$ephost:8076" \
	  $(NEAR_FLAGS) $(AUTOSCALE_FLAGS) $(HTTP_GHCR) $(ghcr_secret)
	@echo '--- enabling snippet annotations on the ingress controller ---'
	bash $(INGRESS_SH) allow-snippets
	@echo '--- hash-router (Ingress: hash % $(SHARDS), pinned $(EXCEPTION_IDS) -> $(EP_GATEWAY)) ---'
	@dns=$$(kubectl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}' 2>/dev/null); \
	dns=$${dns:-10.96.0.10}; \
	echo "using cluster DNS resolver $$dns"; \
	$(HELM) upgrade --install -n $(NAMESPACE) --create-namespace \
	  aeroncache-hash-router $(ROUTER_CHART) \
	  --set interface=http \
	  --set namespace=$(NAMESPACE) \
	  --set readRelease=aeroncache-http --set readPort=7070 \
	  --set shardCount=$(SHARDS) \
	  --set exceptions.enabled=true \
	  --set exceptions.release=$(EP_GATEWAY) --set exceptions.port=7070 \
	  --set 'exceptions.ids=$(EXCEPTION_LIST)' \
	  --set resolver="$$dns"

undeploy: ## Uninstall the hash-router + every routing-hash-exception backend/gateway release in the namespace
	@ns='$(NAMESPACE)'; \
	$(HELM) uninstall -n "$$ns" aeroncache-hash-router --ignore-not-found; \
	rels=$$($(HELM) ls -n "$$ns" -q 2>/dev/null | grep -E '^aeroncache-(cluster-[0-9]+|http-[0-9]+|ephemeral|http-ephemeral)$$' || true); \
	if [ -n "$$rels" ]; then \
	  echo "Uninstalling:"; echo "$$rels" | sed 's/^/  /'; \
	  for r in $$rels; do $(HELM) uninstall -n "$$ns" "$$r" --ignore-not-found; done; \
	else \
	  echo "No routing-hash-exception releases found in '$$ns'."; \
	fi
