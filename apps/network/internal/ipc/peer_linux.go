//go:build linux

package ipc

import (
	"errors"
	"fmt"
	"net"
	"os"
	"strconv"
	"syscall"

	"golang.org/x/sys/unix"
)

// verifyPeerProcess enforces that the local client runs as the same user and
// that its image is one of the NyaDesk UI/host executables installed near the
// daemon. SO_PEERCRED is race-free: the credential is captured at connect time.
func verifyPeerProcess(c net.Conn) error {
	sc, ok := c.(syscall.Conn)
	if !ok {
		return errors.New("IPC client does not expose a syscall connection")
	}
	raw, err := sc.SyscallConn()
	if err != nil {
		return err
	}
	var cred *unix.Ucred
	var credErr error
	if err := raw.Control(func(fd uintptr) {
		cred, credErr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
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
	if cred.Pid <= 0 {
		return errors.New("peer pid unavailable")
	}
	// /proc/<pid>/exe is a magic symlink to the live image; Readlink returns
	// the fully resolved path.
	exe, err := os.Readlink("/proc/" + strconv.Itoa(int(cred.Pid)) + "/exe")
	if err != nil {
		return fmt.Errorf("resolve peer executable: %w", err)
	}
	if !allowedPeerExecutable(exe) {
		return fmt.Errorf("peer executable %q is not an allowed NyaDesk UI/host binary", exe)
	}
	return nil
}
