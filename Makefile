COMPOSE ?= docker compose
BUILDX ?= docker buildx
IMAGE ?= nextia:local
DOCKER_TARGET ?= release
VERSION ?= dev
PROFILE ?= gateway
SERVICE ?= gateway
RUN_ARGS ?=
CONFIG_ARGS ?= --interactive
COMPOSE_BAKE ?= true
NEXTIA_PORT ?= 3210
NEXTIA_BIND ?= 127.0.0.1
NEXTIA_UID ?= $(shell id -u)
NEXTIA_GID ?= $(shell id -g)

export COMPOSE_BAKE
export NEXTIA_IMAGE := $(IMAGE)
export NEXTIA_DOCKER_TARGET := $(DOCKER_TARGET)
export NEXTIA_VERSION := $(VERSION)
export NEXTIA_PORT
export NEXTIA_BIND
export NEXTIA_UID
export NEXTIA_GID

.PHONY: build config up down run agent status shell logs check-buildx

check-buildx:
	$(BUILDX) version >/dev/null

build: check-buildx
	$(COMPOSE) --profile $(PROFILE) build $(SERVICE)

config: check-buildx
	$(COMPOSE) --profile agent run --rm agent onboard $(CONFIG_ARGS)

up: check-buildx
	$(COMPOSE) --profile $(PROFILE) up -d --build $(SERVICE)

down:
	$(COMPOSE) --profile agent --profile gateway down

run:
	$(COMPOSE) --profile agent run --rm agent $(RUN_ARGS)

agent:
	$(COMPOSE) --profile agent run --rm agent agent

status:
	$(COMPOSE) --profile agent run --rm agent status

shell:
	$(COMPOSE) --profile agent run --rm --entrypoint /bin/sh agent

logs:
	$(COMPOSE) --profile $(PROFILE) logs -f $(SERVICE)
