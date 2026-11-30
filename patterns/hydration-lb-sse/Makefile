# Pattern: hydration-lb-sse
#
# Load-balanced hydration over SSE: prime a POOL of near-cache SSE gateways and spread hydrating
# subscriptions across them. One backend feeds N identical aeroncache-sse gateways (one StatefulSet at
# replicaCount=GATEWAYS), each with the server-side near cache ON and primed for the same caches. A
# single Ingress (common/aeroncache-lb-router) round-robins new subscriptions across the pool, so the
# per-subscriber snapshot hydration is served warm and spread N ways instead of all landing on one
# gateway (or cold-hydrating from the cluster).
#
# This is the SSE sibling of the hydration-lb (WebSocket) pattern. SSE is UNI-DIRECTIONAL (read-only):
# there is no bidi socket to write with, so this pattern also deploys ONE aeroncache-http interface as
# the writer the verify seeds through. The near cache (which serves the hydration) is intrinsic to the
# pool, so it is always on — there is no NEAR_CACHE=false form.
#
# CACHE_TYPE selects the shared backend; GATEWAYS sets the pool size:
#   make up                       # clustered backend + 3 warm sse gateways + http writer (default)
#   make up CACHE_TYPE=ephemeral  # single-node ephemeral backend + 3 warm sse gateways + http writer
#   make up GATEWAYS=5            # five warm sse gateways
#   make verify                   # seed via http, prime every gateway, prove hydrations spread across the pool

PATTERN       := hydration-lb-sse
NAMESPACE     ?= aeroncache-patterns
CACHE_TYPE    ?= clustered
NODES         ?= 3
GATEWAYS      ?= 3
WAIT_TIMEOUT  ?= 900s

# The lb-router Ingress needs an ingress-nginx controller (but NOT snippet annotations). INGRESS=true
# makes `make cluster-up` install it locally; CI installs it from prereqs.sh.
INGRESS       := true

# Verify runs in command mode: smoke.sh health-gates the sse pool Service, then verify-hydration-lb-sse.mjs
# seeds via the http writer, primes every pod and proves subscriptions spread across the warm pool (it
# owns its own port-forwards: the ingress controller for subscriptions + the http writer for seeding +
# each pod for prime/metrics).
SMOKE_SERVICE := svc/aeroncache-sse
SMOKE_PORT    := 7072
SMOKE_MODE    := command
SMOKE_CMD     := node verify-hydration-lb-sse.mjs
CACHE_ID      := hydration-lb-sse
export CACHE_TYPE NODES GATEWAYS

include ../../common/pattern.mk

# --- Guards -----------------------------------------------------------------
ifeq ($(filter $(CACHE_TYPE),clustered ephemeral),)
  $(error CACHE_TYPE must be 'clustered' or 'ephemeral' (got '$(CACHE_TYPE)'))
endif
ifeq ($(shell echo '$(NODES)' | grep -qE '^[1-9][0-9]*$$' && echo ok),)
  $(error NODES must be a positive integer (got '$(NODES)'))
endif
ifeq ($(shell echo '$(GATEWAYS)' | grep -qE '^[1-9][0-9]*$$' && echo ok),)
  $(error GATEWAYS must be a positive integer (got '$(GATEWAYS)'))
endif

# --- Backend selection (CACHE_TYPE) -----------------------------------------
# One shared backend feeds the whole pool (and the http writer). IFACE_FLAGS points every interface
# (the sse pool + the http writer) at the same backend.
ifeq ($(CACHE_TYPE),clustered)
  BACKEND_RELEASE := aeroncache-cluster
  BACKEND_CHART   := ./charts/aeroncache-cluster
  BACKEND_EXTRA   := --set replicaCount=$(NODES)
  IFACE_FLAGS     :=
else
  BACKEND_RELEASE := aeroncache-ephemeral
  BACKEND_CHART   := ./charts/aeroncache-ephemeral
  BACKEND_EXTRA   := --set cacheMode=SINGLE
  EPH_HOST        := aeroncache-ephemeral-0.aeroncache-ephemeral.$(NAMESPACE).svc.cluster.local
  IFACE_FLAGS     := --set cacheMode=SINGLE \
                     --set clusterAddresses=$(EPH_HOST) \
                     --set ephemeralRequestEndpoint=$(EPH_HOST):8075 \
                     --set ephemeralResponseControlEndpoint=$(EPH_HOST):8076
endif

BACKEND_GHCR := $(call ghcr_image,aeroncache-cluster,image) \
                $(call ghcr_image,aeroncache-http-clustertools,clustertools.image)
SSE_GHCR     := $(call ghcr_image,aeroncache-sse,image)
HTTP_GHCR    := $(call ghcr_image,aeroncache-http,image)
ROUTER_CHART := $(ROOT_DIR)/common/aeroncache-lb-router

.PHONY: deploy undeploy

deploy: ## Install the shared backend + a pool of GATEWAYS warm sse gateways + an http writer + the lb-router Ingress
	@echo "Deploying hydration-lb-sse: CACHE_TYPE=$(CACHE_TYPE) GATEWAYS=$(GATEWAYS) NODES=$(NODES) into ns '$(NAMESPACE)'"
	@echo '--- shared backend ($(CACHE_TYPE)) ---'
	$(HELM) upgrade --install -n $(NAMESPACE) --create-namespace \
	  $(BACKEND_RELEASE) $(BACKEND_CHART) \
	  $(BACKEND_EXTRA) $(BACKEND_GHCR) $(ghcr_secret)
	@echo '--- sse gateway pool (replicaCount=$(GATEWAYS), near cache ON) ---'
	$(HELM) upgrade --install -n $(NAMESPACE) --create-namespace \
	  aeroncache-sse ./charts/aeroncache-sse -f values/aeroncache-sse.yaml \
	  --set replicaCount=$(GATEWAYS) \
	  --set nearCacheEnabled=true \
	  $(IFACE_FLAGS) $(SSE_GHCR) $(ghcr_secret)
	@echo '--- http writer (SSE is read-only; this seeds the caches) ---'
	$(HELM) upgrade --install -n $(NAMESPACE) --create-namespace \
	  aeroncache-http ./charts/aeroncache-http -f values/aeroncache-http.yaml \
	  $(IFACE_FLAGS) $(HTTP_GHCR) $(ghcr_secret)
	@echo '--- lb-router (Ingress: round-robin subscriptions across the sse pool) ---'
	$(HELM) upgrade --install -n $(NAMESPACE) --create-namespace \
	  aeroncache-lb-router $(ROUTER_CHART) \
	  --set namespace=$(NAMESPACE) \
	  --set service=aeroncache-sse \
	  --set port=7072

undeploy: ## Uninstall the lb-router + sse pool + http writer + backend
	$(HELM) uninstall -n $(NAMESPACE) aeroncache-lb-router --ignore-not-found
	$(HELM) uninstall -n $(NAMESPACE) aeroncache-sse --ignore-not-found
	$(HELM) uninstall -n $(NAMESPACE) aeroncache-http --ignore-not-found
	$(HELM) uninstall -n $(NAMESPACE) aeroncache-cluster --ignore-not-found
	$(HELM) uninstall -n $(NAMESPACE) aeroncache-ephemeral --ignore-not-found
