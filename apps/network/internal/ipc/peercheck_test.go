package ipc

import (
	"os"
	"path/filepath"
	"testing"
)

// TestAllowedPeerExecutableWhitelist pins the image-path policy: only the UI
// and host binaries anchored to the daemon's install directory may attach.
func TestAllowedPeerExecutableWhitelist(t *testing.T) {
	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	own, err = filepath.Abs(own)
	if err != nil {
		t.Fatal(err)
	}
	if resolved, err := filepath.EvalSymlinks(own); err == nil {
		own = resolved
	}
	dir := filepath.Dir(own)
	parent := filepath.Dir(dir)
	unrelated := t.TempDir()

	for _, tc := range []struct {
		name string
		path string
		want bool
	}{
		{"ui beside daemon", filepath.Join(dir, "nyadesk"), true},
		{"windows ui beside daemon", filepath.Join(dir, "nyadesk.exe"), true},
		{"ui one level up", filepath.Join(parent, "nyadesk.exe"), true},
		{"host beside daemon", filepath.Join(dir, "nyadesk-host.exe"), true},
		{"host one level up", filepath.Join(parent, "nyadesk-host.exe"), false},
		{"distro -bin variant", filepath.Join(dir, "nyadesk-bin"), true},
		{"developer cli name", filepath.Join(dir, "net-cli.exe"), false},
		{"ui in unrelated directory", filepath.Join(unrelated, "nyadesk.exe"), false},
		{"empty path", "", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := allowedPeerExecutable(tc.path); got != tc.want {
				t.Fatalf("allowedPeerExecutable(%q) = %t, want %t", tc.path, got, tc.want)
			}
		})
	}
}

// TestUILauncherDeclaredPath pins the development-layout contract: the UI
// launcher passes NYADESK_UI_EXE and the daemon then trusts exactly that image
// directory, instead of the installed bin/../ relationship.
func TestUILauncherDeclaredPath(t *testing.T) {
	uiDir := t.TempDir()
	uiExe := filepath.Join(uiDir, "nyadesk.exe")
	if err := os.WriteFile(uiExe, []byte("stub"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv(uiExeEnv, uiExe)

	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ownDir := filepath.Dir(own)
	other := t.TempDir()

	for _, tc := range []struct {
		name string
		path string
		want bool
	}{
		{"launcher ui image", filepath.Join(uiDir, "nyadesk.exe"), true},
		{"installed sibling no longer trusted", filepath.Join(ownDir, "nyadesk.exe"), false},
		{"launcher directory host", filepath.Join(uiDir, "nyadesk-host.exe"), false},
		{"unrelated directory ui", filepath.Join(other, "nyadesk.exe"), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := allowedPeerExecutable(tc.path); got != tc.want {
				t.Fatalf("allowedPeerExecutable(%q) = %t, want %t", tc.path, got, tc.want)
			}
		})
	}
}
