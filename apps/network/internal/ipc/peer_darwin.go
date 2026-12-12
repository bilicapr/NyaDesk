//go:build darwin

package ipc

import (
	"errors"
	"fmt"
	"net"
	"os"
	"syscall"

	"golang.org/x/sys/unix"
)

// verifyPeerProcess enforces the same-user boundary on macOS with the socket's
// peer credential. Resolving the peer's image path needs proc_pidpath (cgo);
// the desktop app is not shipped for macOS, so the UID check is the enforceable
// part here while Linux and Windows additionally pin the executable image.
func verifyPeerProcess(c net.Conn) error {
	sc, ok := c.(syscall.Conn)
	if !ok {
		return errors.New("IPC client does not expose a syscall connection")
	}
	raw, err := sc.SyscallConn()
	if err != nil {
		return err
	}
	var cred *unix.Xucred
	var credErr error
	if err := raw.Control(func(fd uintptr) {
		cred, credErr = unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
	}); err != nil {
		return err
	}
	if credErr != nil {
		return fmt.Errorf("read peer credentials: %w", credErr)
	}
	if cred == nil {
		return errors.New("peer credentials unavailable")
	}
	if int(cred.Uid) != os.Getuid() {
		return fmt.Errorf("peer uid %d does not match server uid %d", cred.Uid, os.Getuid())
	}
	return nil
}
