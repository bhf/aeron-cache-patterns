# Pattern: bridge-replication
#
# Demonstrate the Aeron Cache Bridge (github.com/bhf/aeron-cache-bridge) as a long-running daemon that
# continuously replicates one cache into another ACROSS cache types, over the Aeron transport.
#
# Topology (one namespace):
#   aeroncache-cluster          ← SOURCE cache: clustered (RAFT, NODES nodes)
#   aeroncache-gateway-src      ←   its Aeron transport gateway (bridge reads from here, UDP 7075/7076)
#   aeroncache-http-src         ←   its HTTP gateway (seed the source via REST / port-forward)
#   aeroncache-ephemeral        ← DESTINATION cache: ephemeral (SINGLE, one pod)
#   aeroncache-gateway-dst      ←   its Aeron transport gateway (bridge writes to here, UDP 7075/7076)
#   aeroncache-http-dst         ←   its HTTP gateway (verify the destination via REST / port-forward)
#   aeron-cache-bridge          ← the bridge daemon: media-driver sidecar + `serve` (HTTP API on 8080)
#
# The bridge connects over Aeron to BOTH gateways, subscribes to the source cache (hydrate + live
# stream) and mirrors every change into the destination cache. The Aeron data path is UDP (not
# port-forwardable), so you SEED the source and VERIFY the destination through the two HTTP gateways:
#   make up                 # stand the whole topology up (clustered source, ephemeral destination)
#   make up NODES=5         # same, but a 5-node RAFT source
#   make verify             # put a key via the source HTTP gateway, watch it appear at the destination
#
# Why two gateways per cache? The bridge speaks Aeron (the aeron-gateway); seeding/verifying is far
# easier over REST (the http gateway), and the HTTP gateway's port-forward is how `make verify` reaches
# in. See the README ("How it works").

PATTERN       := bridge-replication
NAMESPACE     ?= aeroncache-patterns
NODES         ?= 3
WAIT_TIMEOUT  ?= 600s

# --- verify: seed the source HTTP gateway, assert the key replicates to the destination HTTP gateway,
# and show the bridge's state via its HTTP API (see verify-bridge.sh). smoke.sh health-gates the source
# gateway, port-forwards both HTTP gateways (BASE = source, BASE2 = destination), then runs the script.
SMOKE_SERVICE  := svc/aeroncache-http-src
SMOKE_PORT     := 7070
LOCAL_PORT     := 17070
SMOKE_SERVICE2 := svc/aeroncache-http-dst
SMOKE_PORT2    := 7070
LOCAL_PORT2    := 17071
SMOKE_MODE     := command
SMOKE_CMD      := bash verify-bridge.sh
export NODES

include ../../common/pattern.mk

# --- Guards (fail fast, before any helm runs) -------------------------------
ifeq ($(shell echo '$(NODES)' | grep -qE '^[1-9][0-9]*$$' && echo ok),)
  $(error NODES must be a positive integer (got '$(NODES)'))
endif

# --- Images -----------------------------------------------------------------
# Backends + gateways pull from the pinned aeroncache release (common/ghcr.mk). The bridge image lives
# in a SEPARATE repo tagged only by commit SHA (versions.env: BRIDGE_IMAGE/BRIDGE_TAG), so its --set
# flags are built by hand; its media-driver sidecar IS an aeroncache release image, so that rides the
# normal ghcr_image helper.
BACKEND_GHCR := $(call ghcr_image,aeroncache-cluster,image) \
                $(call ghcr_image,aeroncache-http-clustertools,clustertools.image)
GATEWAY_GHCR := $(call ghcr_image,aeroncache-gateway,image) \
                $(call ghcr_image,aeroncache-http-clustertools,clustertools.image)
HTTP_GHCR    := $(call ghcr_image,aeroncache-http,image)
BRIDGE_GHCR  := --set image.repository=$(BRIDGE_IMAGE) \
                --set image.pullPolicy=$(GHCR_PULL_POLICY) \
                --set image.tag=$(BRIDGE_TAG) \
                $(call ghcr_image,aeroncache-media-driver,mediaDriver.image)

# Release names (fixed — one source cache, one destination cache, a gateway pair each, one bridge).
SRC_BACKEND := aeroncache-cluster
SRC_AERON   := aeroncache-gateway-src
SRC_HTTP    := aeroncache-http-src
DST_BACKEND := aeroncache-ephemeral
DST_AERON   := aeroncache-gateway-dst
DST_HTTP    := aeroncache-http-dst
BRIDGE      := aeron-cache-bridge

.PHONY: deploy undeploy

deploy: ## Install source (clustered) + destination (ephemeral) caches, a gateway pair each, and the bridge
	@echo "Deploying bridge-replication: clustered source ($(NODES)-node RAFT) -> ephemeral destination, into ns '$(NAMESPACE)'"
	@set -e; ns='$(NAMESPACE)'; \
	echo '--- SOURCE: clustered cache ---'; \
	$(HELM) upgrade --install -n "$$ns" --create-namespace \
	  "$(SRC_BACKEND)" ./charts/aeroncache-cluster \
	  --set replicaCount=$(NODES) \
	  $(BACKEND_GHCR) $(ghcr_secret); \
	addrs=""; sep=""; for n in $$(seq 0 $$(( $(NODES) - 1 ))); do \
	  addrs="$${addrs}$${sep}$(SRC_BACKEND)-$${n}.$(SRC_BACKEND).$${ns}.svc.cluster.local"; sep='\,'; done; \
	$(HELM) upgrade --install -n "$$ns" --create-namespace \
	  "$(SRC_AERON)" ./charts/aeroncache-gateway -f values/aeroncache-gateway.yaml \
	  --set clusterAddresses="$$addrs" \
	  $(GATEWAY_GHCR) $(ghcr_secret); \
	$(HELM) upgrade --install -n "$$ns" --create-namespace \
	  "$(SRC_HTTP)" ./charts/aeroncache-http -f values/aeroncache-http.yaml \
	  --set clusterAddresses="$$addrs" \
	  $(HTTP_GHCR) $(ghcr_secret); \
	echo '--- DESTINATION: ephemeral cache ---'; \
	ephost="$(DST_BACKEND)-0.$(DST_BACKEND).$${ns}.svc.cluster.local"; \
	$(HELM) upgrade --install -n "$$ns" --create-namespace \
	  "$(DST_BACKEND)" ./charts/aeroncache-ephemeral \
	  --set cacheMode=SINGLE \
	  --set ephemeralResponseControlEndpoint="$$ephost:8076" \
	  $(BACKEND_GHCR) $(ghcr_secret); \
	$(HELM) upgrade --install -n "$$ns" --create-namespace \
	  "$(DST_AERON)" ./charts/aeroncache-gateway -f values/aeroncache-gateway.yaml \
	  --set cacheMode=SINGLE \
	  --set clusterAddresses="$$ephost" \
	  --set ephemeralRequestEndpoint="$$ephost:8075" \
	  --set ephemeralResponseControlEndpoint="$$ephost:8076" \
	  $(GATEWAY_GHCR) $(ghcr_secret); \
	$(HELM) upgrade --install -n "$$ns" --create-namespace \
	  "$(DST_HTTP)" ./charts/aeroncache-http -f values/aeroncache-http.yaml \
	  --set cacheMode=SINGLE \
	  --set clusterAddresses="$$ephost" \
	  --set ephemeralRequestEndpoint="$$ephost:8075" \
	  --set ephemeralResponseControlEndpoint="$$ephost:8076" \
	  $(HTTP_GHCR) $(ghcr_secret); \
	echo '--- waiting for both Aeron gateways to roll out before starting the bridge ---'; \
	$(KUBECTL) rollout status -n "$$ns" statefulset/$(SRC_AERON) --timeout=$(WAIT_TIMEOUT); \
	$(KUBECTL) rollout status -n "$$ns" statefulset/$(DST_AERON) --timeout=$(WAIT_TIMEOUT); \
	echo '--- BRIDGE: aeron-cache-bridge daemon (media-driver sidecar + serve) ---'; \
	$(HELM) upgrade --install -n "$$ns" --create-namespace \
	  "$(BRIDGE)" ./charts/aeron-cache-bridge \
	  --set sourceGateway=$(SRC_AERON) \
	  --set targetGateway=$(DST_AERON) \
	  $(BRIDGE_GHCR) $(ghcr_secret)

undeploy: ## Uninstall the bridge, both gateway pairs and both backends from the namespace
	@ns='$(NAMESPACE)'; \
	for r in $(BRIDGE) $(SRC_HTTP) $(SRC_AERON) $(SRC_BACKEND) $(DST_HTTP) $(DST_AERON) $(DST_BACKEND); do \
	  $(HELM) uninstall -n "$$ns" "$$r" --ignore-not-found; \
	done
