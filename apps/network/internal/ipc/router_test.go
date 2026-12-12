package ipc

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type routerTestHandler struct {
	calls        atomic.Int32
	frames       atomic.Int32
	entered      chan struct{}
	disconnected chan struct{}
}

func (h *routerTestHandler) Call(ctx context.Context, role string, req Request) (any, *Fault) {
	h.calls.Add(1)
	switch req.Method {
	case "bad.response":
		return make(chan int), nil
	case "large.response":
		return strings.Repeat("x", MaxControl), nil
	case "wait.cancel":
		close(h.entered)
		<-ctx.Done()
		return nil, &Fault{"INTERNAL_ERROR", "cancelled"}
	}
	return map[string]string{"role": role}, nil
}

func (h *routerTestHandler) Frame(string, byte, []byte) { h.frames.Add(1) }
func (h *routerTestHandler) Disconnected(string) {
	if h.disconnected != nil {
		close(h.disconnected)
	}
}

func TestRequestParsing(t *testing.T) {
	tests := []struct{ payload, id, code string }{
		{`{"id":"1","method":"device.info"}`, "1", ""},
		{`{"id":"ui-2","method":"session.control","params":null}`, "ui-2", ""},
		{`{"id":"ui-3","method":123,"params":{}}`, "ui-3", "INVALID_REQUEST"},
		{`{"id":"ui-4","method":"session.close","params":[]}`, "ui-4", "INVALID_REQUEST"},
		{`{"id":"bad\nid","method":"device.info"}`, "", "INVALID_REQUEST"},
		{`{"id":"a","method":"A.B"}`, "a", "INVALID_REQUEST"},
		{`{"id":"a","method":"device.info"} {}`, "", "INVALID_REQUEST"},
		{`null`, "", "INVALID_REQUEST"},
	}
	for _, tt := range tests {
		t.Run(tt.payload, func(t *testing.T) {
			req, fault := parseRequest([]byte(tt.payload))
			var got string
			if fault != nil {
				got = fault.Code
			}
			if req.ID != tt.id || got != tt.code {
				t.Fatalf("parsed %v, %v; want ID %q, code %q", req, fault, tt.id, tt.code)
			}
			if tt.code == "" && string(req.Params) != "{}" {
				t.Fatalf("params not normalized: %s", req.Params)
			}
		})
	}
}

func TestControlRouteRejectsInvalidFramesWithoutLosingAlignment(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	h := &routerTestHandler{}
	profile := fmt.Sprintf("test-routes-%d", os.Getpid())
	s, err := Start(ctx, profile, h)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	r, pipe := dialTestPeer(t, ctx, profile, Host, false)
	conn := pipe.(net.Conn)
	_ = conn.SetDeadline(time.Now().Add(4 * time.Second))

	var buf bytes.Buffer
	send := func(kind byte, payload []byte) {
		if err := WriteFrame(&buf, kind, payload); err != nil {
			t.Fatal(err)
		}
	}
	send(Input, []byte(`{"session_id":"1","event":{"kind":"key"}}`)) // Host is not an input producer.
	send(Video, make([]byte, 128<<10))                               // Control pipe may not carry video.
	send(99, []byte("unrecognized"))
	send(Control, []byte(`{"id":"bad","method":"device.info","params":[]}`))
	send(Control, []byte(`{"id":"hello-again","method":"media.hello","params":{}}`))
	send(Control, []byte(`{"id":"invalid-reply","method":"bad.response"}`))
	send(Control, []byte(`{"id":"big-reply","method":"large.response"}`))
	send(Control, []byte(`{"id":"valid","method":"device.info","params":{}}`))
	if err := WriteAll(conn, buf.Bytes()); err != nil {
		t.Fatal(err)
	}
	for _, tt := range []struct{ id, code string }{
		{"bad", "INVALID_REQUEST"}, {"hello-again", "NOT_SUPPORTED"},
		{"invalid-reply", "INTERNAL_ERROR"}, {"big-reply", "INTERNAL_ERROR"}, {"valid", ""},
	} {
		kind, data, err := ReadFrame(r)
		var got Response
		if err != nil || kind != Control || json.Unmarshal(data, &got) != nil || got.ID != tt.id {
			t.Fatalf("expected response %q, got %q, type=%d, error=%v", tt.id, data, kind, err)
		}
		if tt.code != "" && (got.OK || got.Error == nil || got.Error.Code != tt.code) || tt.code == "" && !got.OK {
			t.Fatalf("expected error %q, got %q", tt.code, data)
		}
	}
	if h.frames.Load() != 0 || s.Dropped.Load() != 4 || h.calls.Load() != 4 {
		t.Fatalf("handler dispatched invalid frames: frames=%d dropped=%d calls=%d", h.frames.Load(), s.Dropped.Load(), h.calls.Load())
	}
}

func TestIPCCancelPropagatesToActiveCallsAndListeners(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h := &routerTestHandler{entered: make(chan struct{}), disconnected: make(chan struct{})}
	profile := fmt.Sprintf("test-cancel-%d", os.Getpid())
	s, err := Start(ctx, profile, h)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	_, pipe := dialTestPeer(t, ctx, profile, UI, false)
	pipe.(net.Conn).SetDeadline(time.Now().Add(3 * time.Second))
	if err := WriteFrame(pipe, Control, []byte(`{"id":"r1","method":"wait.cancel"}`)); err != nil {
		t.Fatal(err)
	}
	select {
	case <-h.entered:
	case <-time.After(3 * time.Second):
		t.Fatal("handler did not run")
	}
	cancel()
	select {
	case <-h.disconnected:
	case <-time.After(3 * time.Second):
		t.Fatal("cancel did not close peer")
	}
	if s.HasRole(UI) {
		t.Fatal("closed peer still routable")
	}
	for _, media := range []bool{false, true} {
		deadline := time.Now().Add(time.Second)
		for {
			dialCtx, stop := context.WithDeadline(context.Background(), deadline)
			conn, err := Dial(dialCtx, profile, media)
			stop()
			if err != nil {
				break
			}
			_ = conn.Close()
			if time.Now().After(deadline) {
				t.Fatalf("listener still accepting after cancellation: media=%t", media)
			}
			time.Sleep(time.Millisecond)
		}
	}
}

func TestPartialFrameExpiresButAnIdlePeerDoesNot(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	h := &routerTestHandler{}
	profile := fmt.Sprintf("test-partial-%d", os.Getpid())
	s, err := start(ctx, profile, h, 250*time.Millisecond)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	r, pipe := dialTestPeer(t, ctx, profile, UI, false)
	conn := pipe.(net.Conn)
	_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
	time.Sleep(600 * time.Millisecond)
	if !s.HasRole(UI) {
		t.Fatal("idle control peer closed")
	}
	// Legal header with an incomplete body; no handler sees the request.
	if err := WriteAll(conn, []byte{0x20, 0, 0, 0, Control, '{'}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ReadFrame(r); err == nil {
		t.Fatal("partial frame should close only its peer")
	}
	if h.calls.Load() != 1 {
		t.Fatal("incomplete request reached handler")
	}
}
