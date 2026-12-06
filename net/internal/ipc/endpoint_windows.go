package ipc

import (
	"context"
	"net"
	"os/user"

	"github.com/Microsoft/go-winio"
)

func endpoints(profile string) (string, string) {
	control := `\\.\pipe\nyadesk-net-` + profile
	return control, control + "-media"
}

func listen(path string) (net.Listener, error) {
	current, err := user.Current()
	if err != nil {
		return nil, err
	}
	return winio.ListenPipe(path, &winio.PipeConfig{
		SecurityDescriptor: "D:P(A;;GA;;;SY)(A;;GA;;;" + current.Uid + ")",
		InputBufferSize:    65536,
		OutputBufferSize:   65536,
	})
}

func dial(ctx context.Context, path string) (net.Conn, error) {
	return winio.DialPipeContext(ctx, path)
}
