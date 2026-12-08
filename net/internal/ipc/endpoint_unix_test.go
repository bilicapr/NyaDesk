//go:build linux || darwin

package ipc

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestUnixEndpointsUseSameShortDirectoryForBothChannels(t *testing.T) {
	profile := strings.Repeat("p", 32)
	exact := "/" + strings.Repeat("x", maxSocketPathBytes-len("//nyadesk/"+profile+"/net-media.sock"))
	for _, tc := range []struct{ name, runtime, want string }{
		{"xdg", "/run/user/1000/./", "/run/user/1000/nyadesk/" + profile},
		{"unset", "", "/tmp/nyadesk-1000/" + profile},
		{"relative", "run/user/1000", "/tmp/nyadesk-1000/" + profile},
		{"parent", "/runtime/../run", "/tmp/nyadesk-1000/" + profile},
		{"fits", exact, exact + "/nyadesk/" + profile},
		{"only control fits", exact + "x", "/tmp/nyadesk-1000/" + profile},
		{"non-ASCII", "/tmp/猫", "/tmp/nyadesk-1000/" + profile},
	} {
		t.Run(tc.name, func(t *testing.T) {
			control, media := unixEndpoints(tc.runtime, 1000, profile)
			if control != tc.want+"/net.sock" || media != tc.want+"/net-media.sock" || len(media) > maxSocketPathBytes {
				t.Fatalf("endpoints = %q, %q; want both in %q", control, media, tc.want)
			}
		})
	}
}

func TestUnixEndpointRequiresPrivateDirectories(t *testing.T) {
	runtime, err := os.MkdirTemp("/tmp", "nd-ipc-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(runtime) })
	path, _ := unixEndpoints(runtime, os.Geteuid(), "test")
	l, err := listen(path, false)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	c, err := dial(t.Context(), path)
	if err != nil {
		t.Fatalf("dial using private directories: %v", err)
	}
	c.Close()

	if err := os.Chmod(filepath.Dir(path), 0755); err != nil {
		t.Fatal(err)
	}
	if c, err := dial(t.Context(), path); err == nil {
		c.Close()
		t.Fatal("dial accepted an IPC directory with public permissions")
	}
	link := filepath.Join(runtime, "nyadesk", "linked-profile")
	if err := os.Symlink(filepath.Dir(path), link); err != nil {
		t.Fatal(err)
	}
	if c, err := dial(t.Context(), filepath.Join(link, "net.sock")); err == nil {
		c.Close()
		t.Fatal("dial accepted a directory symlink")
	}
}
