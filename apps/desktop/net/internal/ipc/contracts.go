package ipc

import (
	"context"
	"encoding/json"
)

// VideoDropHandler is an optional interface implemented by Handler to receive
// notifications when an outgoing IPC video frame is dropped due to a full queue.
type VideoDropHandler interface {
	VideoDropped(role string, data []byte)
}

// ConnectHandler is an optional interface implemented by Handler to observe a
// control peer attaching after a successful handshake. It mirrors Disconnected
// so owners can track whether a desktop UI is still driving the daemon.
type ConnectHandler interface {
	Connected(role string)
}

type Fault struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (f *Fault) Error() string { return f.Code + ": " + f.Message }

type Request struct {
	ID     string          `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

type Response struct {
	ID     string `json:"id"`
	OK     bool   `json:"ok"`
	Result any    `json:"result,omitempty"`
	Error  *Fault `json:"error,omitempty"`
}

type Handler interface {
	Call(context.Context, string, Request) (any, *Fault)
	Frame(string, byte, []byte)
	Disconnected(string)
}
