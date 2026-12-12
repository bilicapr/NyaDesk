//go:build windows

package ipc

import (
	"errors"
	"fmt"
	"net"

	"golang.org/x/sys/windows"
)

// verifyPeerProcess rejects local clients whose image is not one of the
// NyaDesk UI/host executables shipped beside the daemon. The named-pipe DACL
// (SYSTEM + the current user SID) already guarantees the same-user boundary,
// so only the image path check is enforced here.
func verifyPeerProcess(c net.Conn) error {
	pipe, ok := c.(interface{ Fd() uintptr })
	if !ok {
		return errors.New("IPC client does not expose a pipe handle")
	}
	var pid uint32
	if err := windows.GetNamedPipeClientProcessId(windows.Handle(pipe.Fd()), &pid); err != nil {
		return fmt.Errorf("read client process id: %w", err)
	}
	proc, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return fmt.Errorf("open client process %d: %w", pid, err)
	}
	defer windows.CloseHandle(proc)
	// QueryFullProcessImageNameW reports ERROR_INSUFFICIENT_BUFFER for images
	// beyond the buffer, so size it for the maximum Win32 path.
	buf := make([]uint16, windows.MAX_LONG_PATH)
	size := uint32(len(buf))
	if err := windows.QueryFullProcessImageName(proc, 0, &buf[0], &size); err != nil {
		return fmt.Errorf("read client image path: %w", err)
	}
	exe := windows.UTF16ToString(buf[:size])
	if !allowedPeerExecutable(exe) {
		return fmt.Errorf("client image %q is not an allowed NyaDesk UI/host executable", exe)
	}
	return nil
}
