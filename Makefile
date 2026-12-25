BIN     := later
PREFIX  ?= $(HOME)/.local
BINDIR  := $(PREFIX)/bin
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
LDFLAGS := -s -w -X main.version=$(VERSION)

.PHONY: build install uninstall check release release-verify release-local clean

# Pure Go, no syscalls beyond flock and the filesystem, so every desktop
# platform the agents run on is fair game.
PLATFORMS ?= darwin/arm64 darwin/amd64 linux/amd64 linux/arm64

build:
	go build -trimpath -ldflags '$(LDFLAGS)' -o $(BIN) .

install: build
	@mkdir -p $(BINDIR)
	install -m 0755 $(BIN) $(BINDIR)/$(BIN)
	@echo "installed $(BINDIR)/$(BIN) ($(VERSION))"

uninstall:
	rm -f $(BINDIR)/$(BIN)

check: build
	go vet ./...
	go test ./...
	./$(BIN) --version > /dev/null
	@echo ok

# Only a VERSION given by the caller: the default above is `git describe`.
RELEASE_VERSION := $(if $(filter file,$(origin VERSION)),,$(VERSION))
BUMP ?= patch

release: ## Release on GitHub Actions: next version (BUMP=minor|major, or VERSION=v1.2.3), formula bumped
	@BUMP="$(BUMP)" VERSION="$(RELEASE_VERSION)" ./scripts/gh-release.sh

release-verify: ## GitHub dry run: build and package the next version; publish nothing
	@VERIFY=1 BUMP="$(BUMP)" VERSION="$(RELEASE_VERSION)" ./scripts/gh-release.sh

release-local: ## Fallback: the same release from this machine (gh and a tap checkout)
	@BINARY="$(BIN)" BUMP="$(BUMP)" VERSION="$(RELEASE_VERSION)" PLATFORMS="$(PLATFORMS)" ./scripts/release.sh

clean:
	rm -rf $(BIN) dist
