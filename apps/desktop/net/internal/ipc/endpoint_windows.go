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

func listen(path string, media bool) (net.Listener, error) {
	current, err := user.Current()
	if err != nil {
		return nil, err
	}
	bufSize := int32(64 << 10)
	if media {
		bufSize = 1 << 20
	}
	return winio.ListenPipe(path, &winio.PipeConfig{
		SecurityDescriptor: "D:P(A;;GA;;;SY)(A;;GA;;;" + current.Uid + ")",
		InputBufferSize:    bufSize,
		OutputBufferSize:   bufSize,
	})
}

func dial(ctx context.Context, path string) (net.Conn, error) {
	return winio.DialPipeContext(ctx, path)
}
