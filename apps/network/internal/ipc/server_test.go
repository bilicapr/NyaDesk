package ipc

import (
	"bufio"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type testIPCHandler struct {
	videoDrops atomic.Int64
}

func (h *testIPCHandler) Call(context.Context, string, Request) (any, *Fault) {
	return map[string]any{"ok": true}, nil
}
func (h *testIPCHandler) Frame(string, byte, []byte) {}
func (h *testIPCHandler) Disconnected(string)        {}
func (h *testIPCHandler) VideoDropped(string, []byte) {
	h.videoDrops.Add(1)
}

func dialTestPeer(t *testing.T, ctx context.Context, profile, role string, media bool) (*bufio.Reader, interface {
	Close() error
	Write([]byte) (int, error)
	Read([]byte) (int, error)
}) {
	t.Helper()
	conn, err := Dial(ctx, profile, media)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	method := "hello"
	params := map[string]any{"role": role}
	if media {
		method = "media.hello"
	} else {
		params["profile"] = profile
		params["proto"] = 1
	}
	pb, _ := json.Marshal(params)
	req, _ := json.Marshal(Request{ID: "h1", Method: method, Params: pb})
	if err := WriteFrame(conn, Control, req); err != nil {
		t.Fatal(err)
	}
	r := bufio.NewReaderSize(conn, 64<<10)
	kind, data, err := ReadFrame(r)
	if err != nil || kind != Control {
		t.Fatalf("handshake reply: kind=%d err=%v", kind, err)
	}
	var resp Response
	if json.Unmarshal(data, &resp) != nil || !resp.OK {
		t.Fatalf("handshake failed: %s", data)
	}
	return r, conn
}

func TestIPCControlPipeSlowReaderCoalescedMouseSurvives(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	profile := fmt.Sprintf("test-coal-%d", os.Getpid())
	h := &testIPCHandler{}
	srv, err := Start(ctx, profile, h)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	hostR, _ := dialTestPeer(t, ctx, profile, Host, false)

	// Blast 2000 coalesced mouse_move frames while Host is NOT reading.
	for i := 0; i < 2000; i++ {
		msg := fmt.Sprintf(`{"session_id":"1","event":{"kind":"mouse_move","screen":0,"x":%.4f,"y":0.5}}`, float64(i)/2000.0)
		srv.BroadcastCoalesced(Host, Input, []byte(msg))
	}
	// Follow with a sentinel key event to confirm control pipe stayed completely alive.
	sentinel := `{"session_id":"1","event":{"kind":"key","code":4,"down":true}}`
	srv.Broadcast(Host, Input, []byte(sentinel))

	if !srv.HasRole(Host) {
		t.Fatal("Host control peer was disconnected during coalesced mouse_move burst")
	}

	gotSentinel := false
	for i := 0; i < 2010; i++ {
		kind, data, err := ReadFrame(hostR)
		if err != nil {
			t.Fatalf("host pipe read failed at %d: %v", i, err)
		}
		if kind == Input && string(data) == sentinel {
			gotSentinel = true
			break
		}
	}
	if !gotSentinel {
		t.Fatal("did not receive sentinel key event after coalesced mouse_move burst")
	}
}

func TestIPCMediaVideoDropCallback(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	profile := fmt.Sprintf("test-vdrop-%d", os.Getpid())
	h := &testIPCHandler{}
	srv, err := Start(ctx, profile, h)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	_, _ = dialTestPeer(t, ctx, profile, UI, false)
	_, _ = dialTestPeer(t, ctx, profile, UI, true)

	// Push 64 large frames (256 KiB each = 16 MiB > 1 MiB pipe buffer + 8 queue) while UI media is paused.
	frame := make([]byte, 256<<10)
	binary.LittleEndian.PutUint64(frame[0:8], 99)
	for i := 0; i < 64; i++ {
		srv.Broadcast(UI, Video, frame)
	}
	if h.videoDrops.Load() == 0 {
		t.Fatal("expected VideoDropHandler.VideoDropped to be invoked on media queue overflow")
	}
}

func TestIPCIdleReadOnlyMediaAndControlSurviveBeyondIOTimeout(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	profile := fmt.Sprintf("test-idle-%d", os.Getpid())
	h := &testIPCHandler{}
	srv, err := start(ctx, profile, h, 150*time.Millisecond)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	uiCtrlR, _ := dialTestPeer(t, ctx, profile, UI, false)
	uiMediaR, _ := dialTestPeer(t, ctx, profile, UI, true)

	// Sleep > 3x ioTimeout with neither pipe writing anything after handshake.
	time.Sleep(500 * time.Millisecond)

	if !srv.HasRole(UI) {
		t.Fatal("idle UI control pipe closed after handshake ioTimeout")
	}

	// Verify both the idle control pipe and read-only media pipe still receive frames cleanly.
	srv.Event(UI, "ping.check", map[string]any{"ok": true})
	kind, _, err := ReadFrame(uiCtrlR)
	if err != nil || kind != Control {
		t.Fatalf("idle control pipe read failed after >3x ioTimeout: kind=%d err=%v", kind, err)
	}

	frame := make([]byte, VideoHeader+16)
	binary.LittleEndian.PutUint64(frame[0:8], 42)
	srv.Broadcast(UI, Video, frame)
	kind, data, err := ReadFrame(uiMediaR)
	if err != nil || kind != Video || len(data) != len(frame) {
		t.Fatalf("idle UI media pipe read failed after >3x ioTimeout: kind=%d len=%d err=%v", kind, len(data), err)
	}
}

// TestEventDroppedWhenOverBudget pins the outbound event guard: an event whose
// JSON exceeds the control frame budget (here '<' characters expand sixfold)
// must be counted and dropped instead of reaching WriteFrame, which would treat
// it as a transport failure and close the receiving role's pipe.
func TestEventDroppedWhenOverBudget(t *testing.T) {
	var srv Server
	payload := strings.Repeat("<", maxEventFrame)
	srv.Event(UI, "session.control", map[string]string{"payload": payload})
	if n := srv.EventDropped.Load(); n != 1 {
		t.Fatalf("EventDropped = %d, want 1 (oversized event must be dropped)", n)
	}
	srv.Event(UI, "ping.check", map[string]any{"ok": true})
	if n := srv.EventDropped.Load(); n != 1 {
		t.Fatalf("EventDropped after a small event = %d, want still 1", n)
	}
}
