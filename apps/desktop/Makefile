# NyaDesk developer entry points for apps/desktop (run from this directory).
#
# The desktop UI is the Flutter project in ../nyadesk_ui; the Windows/Linux/macOS
# window shell is the Rust program in shell/, the media core/host live in ../core
# and the Go network daemon lives in ../network. There is no Qt/CMake project.
#
# `make dist` is the Windows (Git Bash) release path: Go + Rust + Flutter build
# the binaries, scripts/dist.sh packs dist/NyaDesk + the portable ZIP and
# scripts/make-installer.sh (Inno Setup 6 ISCC) builds the installer.
# For Linux/macOS/Android see README.md - their scripts build everything
# themselves. Requires cargo, go, flutter and bash on PATH.

SHELL := /bin/bash
FLUTTER ?= flutter
VERSION := $(shell tr -d '[:space:]' < VERSION)

.PHONY: help all deps core net shell ui dist installer linux macos test test-core \
        test-network test-ui test-server server-dev e2e e2e-input clean

help:
	@echo 'NyaDesk $(VERSION) - make targets:'
	@echo '  deps        cargo fetch (core + shell) and go mod download'
	@echo '  core        cargo build --release -p nyadesk-core -p nyadesk-host (../core)'
	@echo '  net         go build ../network/cmd/nyadesk-net -> ../core/target/release/nyadesk-net.exe'
	@echo '  shell       cargo build --release --manifest-path shell/Cargo.toml'
	@echo '  ui          flutter build windows --release (../nyadesk_ui, installs the Rust shell)'
	@echo '  dist        Windows: core net shell ui + scripts/dist.sh + scripts/make-installer.sh'
	@echo '  installer   only scripts/make-installer.sh (needs dist/NyaDesk from dist.sh)'
	@echo '  linux       bash scripts/dist-linux.sh (Ubuntu 24.04 x64 -> .deb)'
	@echo '  macos       bash scripts/dist-macos.sh (macOS -> .dmg/.zip)'
	@echo '  test        test-core + test-network + test-ui + test-server'
	@echo '  e2e         bash scripts/e2e-local.sh (net-cli path); e2e-input adds --dry-run-input'
	@echo '  server-dev  npm run dev in ../server (wrangler on 8787)'
	@echo '  clean       remove dist/'

all: dist

deps:
	cargo fetch --locked --manifest-path ../core/Cargo.toml
	cargo fetch --locked --manifest-path shell/Cargo.toml
	cd ../network && go mod download

core:
	cd ../core && cargo build --locked --release -p nyadesk-core -p nyadesk-host

net:
	cd ../network && go build -trimpath -ldflags "-s -w" -o ../core/target/release/nyadesk-net.exe ./cmd/nyadesk-net

shell:
	cargo build --locked --release --manifest-path shell/Cargo.toml

ui: shell
	cd ../nyadesk_ui && $(FLUTTER) build windows --release

dist: core net shell ui
	CONFIG=Release bash scripts/dist.sh
	bash scripts/make-installer.sh

installer:
	bash scripts/make-installer.sh

linux:
	bash scripts/dist-linux.sh

macos:
	bash scripts/dist-macos.sh

test: test-core test-network test-ui test-server

test-core:
	cd ../core && cargo test --workspace

test-network:
	cd ../network && go test ./...

test-ui:
	cd ../nyadesk_ui && $(FLUTTER) test

test-server:
	cd ../server && npm test

server-dev:
	cd ../server && npm run dev

e2e:
	bash scripts/e2e-local.sh

e2e-input:
	E2E_INPUT=1 bash scripts/e2e-local.sh

clean:
	rm -rf dist
