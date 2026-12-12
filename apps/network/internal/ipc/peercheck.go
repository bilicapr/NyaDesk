package ipc

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

// Only the desktop UI and the native host may drive the local IPC endpoints.
// The packaged layout keeps nyadesk-host beside nyadesk-net while the UI
// executable sits one directory above the daemon's bin directory (both the
// Windows and Linux installers follow this layout).
const (
	peerNameUI   = "nyadesk"
	peerNameHost = "nyadesk-host"

	// peerVerificationOptOut is a server-side escape hatch for harnesses that
	// connect from a helper binary (net-cli selftest, IPC smoke tests). It is
	// read from the daemon's own environment, which a local client cannot
	// influence; a normal daemon launched by the UI never sets it.
	peerVerificationOptOut = "NYADESK_IPC_ALLOW_UNVERIFIED_PEERS"

	// uiExeEnv is set by the UI when it spawns the daemon. Development builds
	// keep the UI and the daemon in unrelated build directories
	// (build/ui/<config> vs target/<profile>, or build-linux/ui vs build-linux),
	// so the launcher passes its own image path and the daemon trusts exactly
	// that directory. A local client cannot influence the daemon's inherited
	// environment, and it cannot forge its own image path.
	uiExeEnv = "NYADESK_UI_EXE"
)

// peerVerificationDisabled reports whether process identity checks are off for
// this server. Go test binaries opt out automatically so the transport can be
// exercised without shipping copies of the UI/host executables.
func peerVerificationDisabled() bool {
	if os.Getenv(peerVerificationOptOut) == "1" {
		return true
	}
	exe, err := os.Executable()
	if err != nil {
		return false
	}
	base := strings.ToLower(filepath.Base(exe))
	return strings.HasSuffix(base, ".test") || strings.HasSuffix(base, ".test.exe")
}

// allowedPeerExecutable reports whether exe is one of the NyaDesk executables
// permitted to attach. The daemon's own image is the anchor: the host binary
// must live beside it and the UI binary beside it or in its parent directory.
func allowedPeerExecutable(exe string) bool {
	if exe == "" {
		return false
	}
	own, err := os.Executable()
	if err != nil {
		return false
	}
	// Resolve the daemon's own image so a symlinked launch (e.g. /usr/bin ->
	// /usr/lib) compares against the same directory the peer resolves to.
	if resolved, err := filepath.EvalSymlinks(own); err == nil {
		own = resolved
	}
	ownDir := filepath.Dir(own)
	// The peer's image has to be resolved as well, not just the daemon's. macOS
	// hands out /var/folders/... for temp and home paths while the canonical
	// form is /private/var/folders/..., so resolving only one side made the
	// comparison fail and locked the UI out of its own daemon on macOS.
	if resolved, err := filepath.EvalSymlinks(exe); err == nil {
		exe = resolved
	}
	dir := filepath.Dir(exe)
	name := strings.ToLower(filepath.Base(exe))
	name = strings.TrimSuffix(name, ".exe")
	name = strings.TrimSuffix(name, "-bin")
	switch name {
	case peerNameUI:
		// Launcher-declared UI image wins: it covers installed layouts and
		// development builds whose directories are unrelated to the daemon's.
		if ui := os.Getenv(uiExeEnv); ui != "" {
			if resolved, err := filepath.EvalSymlinks(ui); err == nil {
				ui = resolved
			}
			return samePath(dir, filepath.Dir(ui))
		}
		// Fallback for a daemon started outside the UI: the installer keeps the
		// UI one directory above the daemon's bin directory.
		return samePath(dir, ownDir) || samePath(dir, filepath.Dir(ownDir))
	case peerNameHost:
		return samePath(dir, ownDir)
	}
	return false
}

func samePath(a, b string) bool {
	a, b = filepath.Clean(a), filepath.Clean(b)
	// Installer paths on Windows are case-insensitive; Unix paths are not.
	if runtime.GOOS == "windows" {
		return strings.EqualFold(a, b)
	}
	return a == b
}
