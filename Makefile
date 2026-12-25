.PHONY: help all setup deps audit build smoke host-agent host-agent-test releasefmt fmt-check lint test test-profile coverage coverage-profile check ci dialyzer dialyzer-profile support-test

MIX ?= mix
TEST_MAX_CASES ?= 4
BEAM_SCHEDULERS ?= 4
TEST_ENV := ELIXIR_ERL_OPTIONS="+S $(BEAM_SCHEDULERS):$(BEAM_SCHEDULERS)"
TEST_ARGS := --max-cases $(TEST_MAX_CASES)

help:
	@echo "Targets: setup, deps, audit, build, smoke, host-agent, host-agent-test, release,fmt, fmt-check, lint, test, test-profile, coverage, coverage-profile, check, dialyzer, dialyzer-profile, support-test, ci"

# Turns on .githooks/pre-push (format, compile and credo on the files a push changes)
# for this clone and all its worktrees.
setup:
	git config core.hooksPath .githooks
	$(MIX) setup

deps:
	$(MIX) deps.get

# `mix deps.get` only rejects advisories for packages it downloads, so a warm deps/ dir hides them.
audit:
	$(MIX) hex.audit

build:
	$(MIX) build

# The release smoke test, run on the escript: `symphony check` must pass on the
# sample symphony.yml, as it must for the release binary.
smoke: build
	scripts/release/smoke_test.sh bin/symphony symphony.yml

# The host agent (host_agent/), cross-compiled for the Linux machines cloud-init installs it on and
# for the macOS hosts (Apple silicon), and for Windows machines (amd64, a GUI-subsystem .exe: the service
# and its tray icon), into host_agent/dist/symphony-agent-<os>-<arch>: what
# GET /agent/binary/:arch serves from a checkout, and what `make release` puts in the release's
# priv/host_agent/. The Windows installer the /join page serves is built beside them
# (scripts/build-agent-installer.sh).
HOST_AGENT_ARCHES := amd64 arm64
HOST_AGENT_DARWIN_ARCHES := arm64
# Symphony has a host update its agent when the program's SHA-256 differs from the served one's, and a host that waits
# for its update takes no new work. So the same source makes the same bytes in every release, on every machine: no
# build number, commit or time in them (-buildvcs=false), no path (-trimpath), nothing of the machine's own Go
# settings, and one exact Go, which `go` fetches when it is another. scripts/ci/host-agent-build-test.sh proves it.
HOST_AGENT_GO ?= go1.26.12
HOST_AGENT_BUILD := go build -trimpath -buildvcs=false

host-agent: export GOTOOLCHAIN := $(HOST_AGENT_GO)
host-agent: export GOENV := off
host-agent: export GOFLAGS :=
host-agent: export GOEXPERIMENT :=
host-agent: export GOWORK := off
host-agent: export GOAMD64 := v1
host-agent: export GOARM64 := v8.0
host-agent:
	cd host_agent && for arch in $(HOST_AGENT_ARCHES); do \
		CGO_ENABLED=0 GOOS=linux GOARCH=$$arch $(HOST_AGENT_BUILD) \
			-ldflags "-s -w" \
			-o dist/symphony-agent-linux-$$arch ./cmd/symphony-agent || exit 1; \
	done
	cd host_agent && for arch in $(HOST_AGENT_DARWIN_ARCHES); do \
		CGO_ENABLED=0 GOOS=darwin GOARCH=$$arch $(HOST_AGENT_BUILD) \
			-ldflags "-s -w" \
			-o dist/symphony-agent-darwin-$$arch ./cmd/symphony-agent || exit 1; \
	done
	cd host_agent && CGO_ENABLED=0 GOOS=windows GOARCH=amd64 $(HOST_AGENT_BUILD) \
		-ldflags "-s -w -H windowsgui" \
		-o dist/symphony-agent-windows-amd64.exe ./cmd/symphony-agent
	scripts/build-agent-installer.sh

host-agent-test:
	cd host_agent && test -z "$$(gofmt -l .)" && go vet ./... && go test -race ./...

# The plain `mix release`, ERTS included, that Symphony.app carries in
# Contents/Resources/symphony-release (`make -C macos bundle SYMPHONY_RELEASE=...`), with the host
# agent's binaries in its priv/host_agent/.
RELEASE_DIR := _build/prod/rel/symphony

release: host-agent
	mkdir -p priv/host_agent
	cp host_agent/dist/symphony-agent-linux-* host_agent/dist/symphony-agent-darwin-* host_agent/dist/symphony-agent-windows-* host_agent/dist/symphony-agent-installer-* priv/host_agent/
	MIX_ENV=prod $(MIX) deps.get --only prod
	MIX_ENV=prod $(MIX) release symphony --overwrite
	@echo "Release: $(CURDIR)/$(RELEASE_DIR)"

fmt:
	$(MIX) format

fmt-check:
	$(MIX) format --check-formatted

lint:
	$(MIX) lint

coverage:
	$(TEST_ENV) $(MIX) test --cover $(TEST_ARGS)

coverage-profile:
	$(TEST_ENV) $(MIX) test --cover --slowest 20 $(TEST_ARGS)

test:
	$(TEST_ENV) $(MIX) test $(TEST_ARGS)

test-profile:
	$(TEST_ENV) $(MIX) test --slowest 20 $(TEST_ARGS)

dialyzer:
	$(MIX) deps.get
	$(MIX) dialyzer --format short

dialyzer-profile:
	$(MIX) deps.get
	time $(MIX) dialyzer --format short

# The shared test helpers' own tests (test/support/README.md): stdlib Python, no build, no sudo.
support-test:
	python3 -m unittest discover -s test/support/tests -v

check:
	$(MAKE) fmt-check
	$(MAKE) lint
	$(MAKE) build
	$(MAKE) test

ci:
	$(MAKE) setup
	$(MAKE) audit
	$(MAKE) smoke
	$(MAKE) fmt-check
	$(MAKE) lint
	$(MAKE) coverage
	$(MAKE) dialyzer

all: ci
