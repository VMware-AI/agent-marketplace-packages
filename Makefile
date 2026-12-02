# Makefile for agent-marketplace-packages
#
# Run `make help` for a list of targets.

# Image build/push settings.
# Same shape as agent-platform-backend's Makefile so dual-arch release
# workflow is uniform across the two repos: VERSION is the single source of
# truth (read from the VERSION file at the repo root).
IMAGE       ?= agent-marketplace-api
REGISTRY    ?= quay.io/vmware-ai
PLATFORMS   ?= linux/amd64,linux/arm64
BUILDER     ?= agent-platform-builder
# Host platform for single-arch local builds — override if you need to
# emulate the other arch: `make build-images-local LOCAL_PLATFORM=linux/arm64`.
LOCAL_PLATFORM ?= linux/$(shell $(GO) env GOARCH 2>/dev/null || echo amd64)
VERSION     := $(shell cat VERSION 2>/dev/null || echo dev)

# dev-tag: version + UTC date — varies per build for traceability during dev.
# release-tag: fixed version only — one immutable tag per release.
DEV_TAG     ?= $(VERSION)-$(shell date -u +%Y%m%d)

# TAG is a backwards-compatible alias for RELEASE_TAG: `make release-images
# TAG=v0.1.0-20250729` still works. New call sites should use the explicit
# RELEASE_TAG / DEV_TAG names.
TAG         ?=
RELEASE_TAG ?= $(if $(strip $(TAG)),$(TAG),$(VERSION))


BIN_DIR      ?= bin
GO          ?= go
LINUX_ARCH  ?= amd64
# ---- Build ----
.PHONY: build
build: ## Build both binaries (marketplace-api + agentpkg) into $(BIN_DIR)
	@mkdir -p $(BIN_DIR)
	$(GO) build -trimpath -ldflags="-s -w" -o $(BIN_DIR)/marketplace-api ./cmd/marketplace-api
	$(GO) build -trimpath -ldflags="-s -w" -o $(BIN_DIR)/agentpkg        ./cmd/agentpkg

.PHONY: build-api
build-api: ## Build only marketplace-api
	@mkdir -p $(BIN_DIR)
	$(GO) build -trimpath -ldflags="-s -w" -o $(BIN_DIR)/marketplace-api ./cmd/marketplace-api

.PHONY: build-agentpkg
build-agentpkg: ## Build only agentpkg CLI
	@mkdir -p $(BIN_DIR)
	$(GO) build -trimpath -ldflags="-s -w" -o $(BIN_DIR)/agentpkg ./cmd/agentpkg

# Cross-compile agentpkg for Linux. Standalone — no dependency on `build`
# or `build-agentpkg`, since the host build isn't useful here and would
# just waste a build slot. Override the arch from the CLI:
#   make build-agentpkg-linux LINUX_ARCH=arm64
.PHONY: build-agentpkg-linux
build-agentpkg-linux: ## Cross-compile agentpkg for Linux (LINUX_ARCH=amd64|arm64, default amd64)
	@mkdir -p $(BIN_DIR)
	GOOS=linux GOARCH=$(LINUX_ARCH) $(GO) build -trimpath -ldflags="-s -w" -o $(BIN_DIR)/agentpkg-linux-$(LINUX_ARCH) ./cmd/agentpkg

# Cross-compile marketplace-api for Linux. Standalone — no dependency on
# `build` or `build-api`, since the host build isn't useful here and would
# just waste a build slot. Override the arch from the CLI:
#   make build-api-linux LINUX_ARCH=arm64
#
# Writes to $(BIN_DIR)/marketplace-api-linux-$(LINUX_ARCH), mirroring
# `build-agentpkg-linux`. The previous `build-linux` recipe wrote to the
# unsuffixed `bin/marketplace-api`, which silently clobbered the host
# build when the two targets ran in parallel — the suffixed path makes
# that collision impossible.
.PHONY: build-api-linux
build-api-linux: ## Cross-compile marketplace-api for Linux (LINUX_ARCH=amd64|arm64, default amd64)
	@mkdir -p $(BIN_DIR)
	GOOS=linux GOARCH=$(LINUX_ARCH) $(GO) build -trimpath -ldflags="-s -w" -o $(BIN_DIR)/marketplace-api-linux-$(LINUX_ARCH) ./cmd/marketplace-api

.PHONY: build-linux
build-linux: ## Cross-compile marketplace-api for Linux amd64 (alias for build-api-linux)
	$(MAKE) build-api-linux

# ---- Test ----
.PHONY: test
test: ## Run unit tests
	$(GO) test -race -count=1 ./...

.PHONY: lint
lint: ## Run go vet
	$(GO) vet ./...

# ---- OpenAPI ----
# The spec lives at docs/api/openapi.json (canonical, hand-edited).
# internal/server/openapi.json is a byte-identical copy consumed by
# `//go:embed` — regenerate with `make openapi-embed` after editing
# the canonical file.
.PHONY: openapi-embed
openapi-embed: ## Copy docs/api/openapi.json → internal/server/openapi.json for go:embed
	cp docs/api/openapi.json internal/server/openapi.json

.PHONY: openapi-check
openapi-check: ## Validate docs/api/openapi.json matches embed copy + apitypes/skills types + router paths
	$(GO) run ./tools/openapi-check ./docs/api/openapi.json ./internal/server/openapi.json ./internal/apitypes ./internal/skills

# ---- Skills smoke (Phase 10) ----
# End-to-end exercise of the full skills lifecycle against a running
# marketplace-api. Assumes `make build` has produced ./bin/{marketplace-api,agentpkg}.
# Server is launched on 127.0.0.1:18443 against /tmp/skills-smoke/dist with
# password "testpw" — both agent + server read from the same temp dir.
.PHONY: skills-smoke
skills-smoke: build ## Run end-to-end skills smoke test (author → repo → consumer → delete)
	@./tools/skills-smoke.sh

.PHONY: skills-smoke-clean
skills-smoke-clean: ## Tear down /tmp/skills-smoke and stop the marketplace-api spawned by smoke
	@rm -rf /tmp/skills-smoke
	@pkill -f 'marketplace-api --config /tmp/skills-smoke/config.yaml' 2>/dev/null || true

# ---- Container ----
# Build the image into the local Docker daemon under the tag the compose
# file expects (deploy/compose/docker-compose.yml pins :latest), so
# `docker compose up` reuses the local build instead of pulling from
# quay.io. Nothing is pushed.
.PHONY: docker-build
docker-build: ## Build the marketplace-api image into the local Docker daemon (:latest, no push)
	docker build -f deploy/docker/Dockerfile -t $(REGISTRY)/$(IMAGE):latest .

.PHONY: docker-run
docker-run: docker-build ## Build + run locally (requires .env and config/config.yaml)
	@if [ ! -f deploy/.env ]; then \
		cp deploy/config/.env.example deploy/.env; \
		echo "Created deploy/.env with placeholder password — EDIT IT"; \
	fi
	@if [ ! -f deploy/compose/config.yaml ]; then \
		cp config/marketplace-api.example.yaml deploy/compose/config.yaml; \
		echo "Created deploy/compose/config.yaml from example"; \
	fi
	docker compose -f deploy/compose/docker-compose.yml --env-file deploy/.env up

.PHONY: docker-stop
docker-stop: ## Stop local stack
	docker compose -f deploy/compose/docker-compose.yml down

# Multi-arch build + push to $(REGISTRY). Tags the image with $(RELEASE_TAG)
# (fixed version — one immutable tag per release) + :latest at every
# supported platform in $(PLATFORMS). Always pushes — pushes are not
# undoable; keep prod tags deliberate.
#
# Notes:
#   - Requires the docker buildx plugin (Docker 19.03+). On Apple Silicon
#     hosts you may need to `docker buildx create --use` once.
#   - The default Dockerfile (deploy/docker/Dockerfile) is multi-arch capable
#     because its base images (golang:1.23-alpine, alpine:3.20) are
#     multi-arch manifests. Dockerfile.local uses a pre-built binary and
#     therefore needs one build per arch — switch DOCKERFILE below if you
#     choose that path.
#   - Override any of REGISTRY, IMAGE, RELEASE_TAG, PLATFORMS from the CLI.
.PHONY: release-images
release-images: ## Build + push multi-arch release image to $(REGISTRY) as $(RELEASE_TAG) + :latest
	docker buildx create --name $(BUILDER) --use --driver docker-container 2>/dev/null || true
	docker buildx build \
		--builder $(BUILDER) \
		--platform $(PLATFORMS) \
		--tag $(REGISTRY)/$(IMAGE):$(RELEASE_TAG) \
		--tag $(REGISTRY)/$(IMAGE):latest \
		--push \
		-f deploy/docker/Dockerfile \
		.

# Multi-arch build + push for development. Tags $(DEV_TAG) only — version +
# UTC date, so every dev build is traceable — and never touches :latest or
# the immutable $(RELEASE_TAG). Always pushes.
.PHONY: build-images
build-images: ## Build + push multi-arch dev image to $(REGISTRY) as $(DEV_TAG)
	docker buildx create --name $(BUILDER) --use --driver docker-container 2>/dev/null || true
	docker buildx build \
		--builder $(BUILDER) \
		--platform $(PLATFORMS) \
		--tag $(REGISTRY)/$(IMAGE):$(DEV_TAG) \
		--push \
		-f deploy/docker/Dockerfile \
		.

# Single-arch dev build, loaded into the local Docker daemon only. No push,
# no :latest. Tagged $(DEV_TAG) so the local image is traceable to the build
# that produced it.
.PHONY: build-images-local
build-images-local: ## Build dev image for the local Docker daemon only (no push)
	docker buildx create --name $(BUILDER) --use --driver docker-container 2>/dev/null || true
	docker buildx build \
		--builder $(BUILDER) \
		--platform $(LOCAL_PLATFORM) \
		--tag $(REGISTRY)/$(IMAGE):$(DEV_TAG) \
		--load \
		-f deploy/docker/Dockerfile \
		.

# ---- Cleanup ----
.PHONY: clean
clean: ## Remove build artifacts
	rm -rf $(BIN_DIR)

.PHONY: help
help: ## Show this help
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z_-]+:.*?## / {printf "\033[36m%-20s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.DEFAULT_GOAL := help