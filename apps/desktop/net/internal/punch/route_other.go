//go:build !windows

package punch

import (
	"errors"
	"net"
)

func listenOnPhysicalInterface(string, int) (*net.UDPConn, string, uint32, error) {
	return nil, "", 0, errors.New("physical interface binding is only supported on Windows")
}
