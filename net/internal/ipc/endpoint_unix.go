//go:build linux || darwin

package ipc

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// Keep path selection in sync with ui/src/localipc.cpp and host/src/ipc.rs.
// Darwin's sun_path has room for 103 bytes plus the terminating NUL.
const maxSocketPathBytes = 103

func endpoints(profile string) (string, string) {
	return unixEndpoints(os.Getenv("XDG_RUNTIME_DIR"), os.Geteuid(), profile)
}

func unixEndpoints(runtimeDir string, uid int, profile string) (string, string) {
	// Require printable ASCII for the shared path: Qt applies native filename
	// encoding on Unix (including Unicode normalization on macOS).
	if filepath.IsAbs(runtimeDir) && !strings.Contains("/"+runtimeDir+"/", "/../") &&
		strings.IndexFunc(runtimeDir, func(r rune) bool { return r < ' ' || r > '~' }) == -1 {
		dir := filepath.Join(runtimeDir, "nyadesk", profile)
		media := filepath.Join(dir, "net-media.sock")
		if len(media) <= maxSocketPathBytes {
			return filepath.Join(dir, "net.sock"), media
		}
	}
	// A per-user, short fallback also works on macOS, where TMPDIR can be
	// too long for a socket path at the maximum supported profile length.
	dir := filepath.Join(fmt.Sprintf("/tmp/nyadesk-%d", uid), profile)
	return filepath.Join(dir, "net.sock"), filepath.Join(dir, "net-media.sock")
}

func checkSocketDirs(path string, create bool) error {
	dir := filepath.Dir(path)
	for _, part := range []string{filepath.Dir(dir), dir} {
		if create {
			if err := os.Mkdir(part, 0700); err != nil && !errors.Is(err, os.ErrExist) {
				return err
			}
		}
		info, err := os.Lstat(part)
		if err != nil {
			return err
		}
		stat, ok := info.Sys().(*syscall.Stat_t)
		if !info.IsDir() || info.Mode().Perm()&0077 != 0 || !ok || stat.Uid != uint32(os.Geteuid()) {
			return errors.New("IPC directory must be private and owned by the current user: " + part)
		}
	}
	return nil
}

func listen(path string, _ bool) (net.Listener, error) {
	if err := checkSocketDirs(path, true); err != nil {
		return nil, err
	}
	if info, err := os.Lstat(path); err == nil && info.Mode()&os.ModeSocket != 0 {
		c, dialErr := net.DialTimeout("unix", path, 500*time.Millisecond)
		if dialErr == nil {
			c.Close()
			return nil, errors.New("IPC endpoint is already in use: " + path)
		}
		if errors.Is(dialErr, syscall.ECONNREFUSED) {
			if err := os.Remove(path); err != nil {
				return nil, err
			}
		}
	}
	return net.Listen("unix", path)
}

func dial(ctx context.Context, path string) (net.Conn, error) {
	if err := checkSocketDirs(path, false); err != nil {
		return nil, err
	}
	return (&net.Dialer{}).DialContext(ctx, "unix", path)
}
