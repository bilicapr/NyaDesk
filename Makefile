# NyaDesk top-level build.
# Usage: make [all|core|net|ui|deploy|dist|test|clean|server-dev|e2e|e2e-ui|e2e-input]
#
# Requires cargo, go and cmake on PATH. Windows uses the Qt MSVC kit and
# Visual Studio generator; on Unix the native CMake generator finds system Qt.
# Set QTDIR or QT_PREFIX for a Qt kit outside the default CMake search paths.
#
# The Cloudflare Worker signaling service lives in its own repository next to
# this one (NyaDesk_SERVER); SERVER_DIR can point elsewhere.

CARGO ?= cargo
GO ?= go
CMAKE ?= cmake
CONFIG ?= Debug
BUILD_DIR ?= build
QT_PREFIX ?= $(QTDIR)
WINDEPLOYQT ?= $(QT_PREFIX)/bin/windeployqt.exe
SERVER_DIR ?= ../NyaDesk_SERVER

.PHONY: all core ffmpeg-deps net configure ui deploy dist test clean server-dev e2e e2e-ui e2e-input

all: core net ui

core: ffmpeg-deps
	$(CARGO) build --workspace

# Only Windows currently uses the FFmpeg development kit.
ffmpeg-deps:
ifeq ($(OS),Windows_NT)
	bash scripts/ffmpeg-deps.sh
endif

net:
	cd net && $(GO) build ./...

configure:
ifeq ($(OS),Windows_NT)
	@test -n "$(QT_PREFIX)" || (echo "QT_PREFIX/QTDIR is not set; run scripts/setup-toolchain.ps1 once or pass QT_PREFIX=..." >&2; exit 1)
	$(CMAKE) -S . -B $(BUILD_DIR) -G "Visual Studio 17 2022" -A x64 -DCMAKE_PREFIX_PATH="$(QT_PREFIX)"
else
	$(CMAKE) -S . -B $(BUILD_DIR) -DCMAKE_BUILD_TYPE="$(CONFIG)" $(if $(QT_PREFIX),-DCMAKE_PREFIX_PATH="$(QT_PREFIX)")
endif

ui: configure
	$(CMAKE) --build $(BUILD_DIR) --config $(CONFIG)

ifeq ($(OS),Windows_NT)
deploy: ui
	"$(WINDEPLOYQT)" --debug --no-translations "$(BUILD_DIR)/ui/$(CONFIG)/nyadesk.exe"

# Assemble dist/NyaDesk-win64-<version>.zip and dist/NyaDesk-Setup-<version>.exe.
dist: deploy
	cd net && $(GO) build -o ../target/debug/nyadesk-net.exe ./cmd/nyadesk-net
	$(CARGO) build -p nyadesk-host
	CONFIG=$(CONFIG) bash scripts/dist.sh
	bash scripts/make-installer.sh
else ifeq ($(shell uname -s),Linux)
deploy:
	@echo "$@ currently requires Windows; use 'make ui' for a Linux development build." >&2; exit 1

dist:
	bash scripts/dist-linux.sh
else
deploy dist:
	@echo "$@ currently requires Windows; use 'make ui' for a Unix development build." >&2; exit 1
endif

test:
	$(CARGO) test --workspace
	cd net && $(GO) test ./...

clean:
	$(CMAKE) -E remove_directory $(BUILD_DIR)
	$(CARGO) clean

server-dev:
	cd $(SERVER_DIR) && npm run dev

ifeq ($(OS),Windows_NT)
# Local end-to-end: Worker + net A + host + net B + video frames.
e2e:
	bash scripts/e2e-local.sh

# Same, but launches the Qt UI instead of net-cli and screenshots it.
e2e-ui:
	E2E_UI=1 bash scripts/e2e-local.sh

# End-to-end including the input path (host logs events instead of injecting).
e2e-input:
	E2E_INPUT=1 bash scripts/e2e-local.sh
else
e2e e2e-ui e2e-input:
	@echo "$@ needs Windows capture; use 'cd net && go run ./cmd/net-cli selftest' on Unix." >&2; exit 1
endif
