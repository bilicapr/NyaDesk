# NyaDesk top-level build.
# Usage: make [all|core|net|ui|deploy|dist|test|clean|server-dev|e2e|e2e-ui|e2e-input]
#
# Requires cargo, go, cmake on PATH. QTDIR must point at the Qt MSVC kit
# (scripts/setup-toolchain.ps1 sets it for new shells), or pass QT_PREFIX=...
# The CMake project uses the Visual Studio generator, so no vcvars shell is
# needed for compilation.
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

# Stage the FFmpeg runtime DLLs next to the dev executables (Windows).
ffmpeg-deps:
	bash scripts/ffmpeg-deps.sh

net:
	cd net && $(GO) build ./...

configure:
	@test -n "$(QT_PREFIX)" || (echo "QT_PREFIX/QTDIR is not set; run scripts/setup-toolchain.ps1 once or pass QT_PREFIX=..." >&2; exit 1)
	$(CMAKE) -S . -B $(BUILD_DIR) -G "Visual Studio 17 2022" -A x64 -DCMAKE_PREFIX_PATH="$(QT_PREFIX)"

ui: configure
	$(CMAKE) --build $(BUILD_DIR) --config $(CONFIG)

deploy: ui
	"$(WINDEPLOYQT)" --debug --no-translations "$(BUILD_DIR)/ui/$(CONFIG)/nyadesk.exe"

# Assemble dist/NyaDesk-win64-<version>.zip and dist/NyaDesk-Setup-<version>.exe.
dist: deploy
	cd net && $(GO) build -o ../target/debug/nyadesk-net.exe ./cmd/nyadesk-net
	$(CARGO) build -p nyadesk-host
	CONFIG=$(CONFIG) bash scripts/dist.sh
	bash scripts/make-installer.sh

test:
	$(CARGO) test --workspace
	cd net && $(GO) test ./...

clean:
	$(CMAKE) -E remove_directory $(BUILD_DIR)
	$(CARGO) clean

server-dev:
	cd $(SERVER_DIR) && npm run dev

# Local end-to-end: Worker + net A + host + net B + video frames.
e2e:
	bash scripts/e2e-local.sh

# Same, but launches the Qt UI instead of net-cli and screenshots it.
e2e-ui:
	E2E_UI=1 bash scripts/e2e-local.sh

# End-to-end including the input path (host logs events instead of injecting).
e2e-input:
	E2E_INPUT=1 bash scripts/e2e-local.sh
