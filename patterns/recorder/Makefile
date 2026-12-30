# Pattern: recorder
#
# Record every change to a cache into Postgres with the Aeron Cache Recorder (github.com/bhf/aeron-cache-recorder).
#
# Topology (one namespace):
#   aeroncache-cluster | aeroncache-ephemeral   the cache, by CACHE_TYPE
#   aeroncache-http                             its HTTP gateway: where you write
#   aeroncache-ws                               its WebSocket gateway: what the recorder subscribes to
#   aeron-cache-recorder                        the recorder, with a REST API on 8080
#   aeron-cache-recorder-postgres               the database it writes to
#
#   make up                       # clustered (default)
#   make up CACHE_TYPE=ephemeral  # single-node ephemeral
#   make verify                   # change a cache and find the changes in the database
#   make events                   # print what has been recorded

PATTERN       := recorder
NAMESPACE     ?= aeroncache-patterns
CACHE_TYPE    ?= clustered

# verify writes through the HTTP gateway (BASE) and checks the recorder's API (BASE2) and database.
SMOKE_SERVICE  := svc/aeroncache-http
SMOKE_PORT     := 7070
LOCAL_PORT     := 17070
SMOKE_SERVICE2 := svc/aeron-cache-recorder
SMOKE_PORT2    := 8080
LOCAL_PORT2    := 18080
SMOKE_MODE     := command
SMOKE_CMD      := bash verify-recorder.sh

include ../../common/pattern.mk

# --- Backend selection (CACHE_TYPE) -----------------------------------------
ifeq ($(CACHE_TYPE),clustered)
  BACKEND_RELEASE := aeroncache-cluster
  BACKEND_CHART   := ./charts/aeroncache-cluster
  BACKEND_EXTRA   :=
  GATEWAY_FLAGS   :=
else ifeq ($(CACHE_TYPE),ephemeral)
  BACKEND_RELEASE := aeroncache-ephemeral
  BACKEND_CHART   := ./charts/aeroncache-ephemeral
  BACKEND_EXTRA   := --set cacheMode=SINGLE
  EPH_HOST        := aeroncache-ephemeral-0.aeroncache-ephemeral.$(NAMESPACE).svc.cluster.local
  GATEWAY_FLAGS   := --set cacheMode=SINGLE \
                     --set clusterAddresses=$(EPH_HOST) \
                     --set ephemeralRequestEndpoint=$(EPH_HOST):8075 \
                     --set ephemeralResponseControlEndpoint=$(EPH_HOST):8076
else
  $(error CACHE_TYPE must be 'clustered' or 'ephemeral' (got '$(CACHE_TYPE)'))
endif

BACKEND_GHCR := $(call ghcr_image,aeroncache-cluster,image) \
                $(call ghcr_image,aeroncache-http-clustertools,clustertools.image)
# The recorder is a separate project, so its image is pinned separately (versions.env).
RECORDER_GHCR := --set image.repository=$(RECORDER_IMAGE) \
                 --set image.pullPolicy=$(GHCR_PULL_POLICY) \
                 --set image.tag=$(RECORDER_TAG)

INSTALL := $(HELM) upgrade --install -n $(NAMESPACE) --create-namespace

.PHONY: deploy undeploy events

deploy: ## Install the $(CACHE_TYPE) backend, its HTTP and WebSocket gateways, Postgres and the recorder
	@echo "Deploying recorder pattern with CACHE_TYPE=$(CACHE_TYPE) NEAR_CACHE=$(NEAR_CACHE)"
	$(INSTALL) $(BACKEND_RELEASE) $(BACKEND_CHART) \
	  $(BACKEND_EXTRA) $(BACKEND_GHCR) $(ghcr_secret)
	$(INSTALL) aeroncache-http ./charts/aeroncache-http -f values/aeroncache-http.yaml \
	  $(GATEWAY_FLAGS) $(NEAR_FLAGS) $(AUTOSCALE_FLAGS) $(call ghcr_image,aeroncache-http,image) $(ghcr_secret)
	$(INSTALL) aeroncache-ws ./charts/aeroncache-ws -f values/aeroncache-ws.yaml \
	  $(GATEWAY_FLAGS) $(NEAR_FLAGS) $(AUTOSCALE_FLAGS) $(call ghcr_image,aeroncache-ws,image) $(ghcr_secret)
	$(INSTALL) aeron-cache-recorder ./charts/aeron-cache-recorder $(RECORDER_GHCR) $(ghcr_secret)

undeploy: ## Uninstall everything, including the recorded data
	@for r in aeron-cache-recorder aeroncache-ws aeroncache-http aeroncache-cluster aeroncache-ephemeral; do \
	  $(HELM) uninstall -n $(NAMESPACE) "$$r" --ignore-not-found; \
	done
	@# Helm leaves the volumes of a StatefulSet behind.
	@$(KUBECTL) delete pvc -n $(NAMESPACE) data-aeron-cache-recorder-postgres-0 --ignore-not-found

events: ## Print the 50 most recently recorded events
	@$(KUBECTL) exec -n $(NAMESPACE) aeron-cache-recorder-postgres-0 -- psql -U recorder recordings -c \
	  "SELECT r.name, e.seq, e.received_at, e.cache_id, e.event_type, e.item_key, e.item_value \
	   FROM recording_events e JOIN recordings r ON r.id = e.recording_id ORDER BY e.received_at DESC, e.seq DESC LIMIT 50"
