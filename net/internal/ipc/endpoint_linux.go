package ipc

import (
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

func endpoints(profile string) (string, string) {
	base := os.Getenv("XDG_RUNTIME_DIR")
	if base == "" {
		base = os.TempDir()
	}
	dir := filepath.Join(base, "nyadesk", profile)
	return filepath.Join(dir, "net.sock"), filepath.Join(dir, "net-media.sock")
}

func listen(path string, _ bool) (net.Listener, error) {
	dir := filepath.Dir(path)
	for _, part := range []string{filepath.Dir(dir), dir} {
		if err := os.Mkdir(part, 0700); err != nil && !errors.Is(err, os.ErrExist) {
			return nil, err
		}
		info, err := os.Lstat(part)
		if err != nil {
			return nil, err
		}
		if !info.IsDir() || info.Mode().Perm()&0077 != 0 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
			return nil, errors.New("IPC directory must be private and owned by the current user: " + part)
		}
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
	return (&net.Dialer{}).DialContext(ctx, "unix", path)
}
