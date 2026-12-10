package session

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"testing"
	"time"

	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
)

// sessionFileSHA256 is a syntactically valid 64-char digest for control tests.
const sessionFileSHA256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

// waitFileFrames polls the fake sink until the EOF marker (an 8-byte payload)
// arrives for the host role.
func waitFileFrames(t *testing.T, sink *fakeSink, timeout time.Duration) []recordedFrame {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		frames := sink.findFrames(ipc.Host, ipc.File)
		if len(frames) > 0 && len(frames[len(frames)-1].data) == ipc.FileSessionPrefix {
			return frames
		}
		time.Sleep(10 * time.Millisecond)
	}
	frames := sink.findFrames(ipc.Host, ipc.File)
	t.Fatalf("timed out waiting for the file EOF frame (%d frames, last %d bytes)",
		len(frames), len(frames[len(frames)-1].data))
	return nil
}

// filePayload rebuilds the transferred bytes and validates the session number
// prefix of every delivered kind 6 frame.
func filePayload(t *testing.T, frames []recordedFrame, wantSession uint64) []byte {
	t.Helper()
	if len(frames) == 0 {
		t.Fatal("no file frames delivered")
	}
	if len(frames[len(frames)-1].data) != ipc.FileSessionPrefix {
		t.Fatalf("last frame = %d bytes, want the %d-byte EOF marker",
			len(frames[len(frames)-1].data), ipc.FileSessionPrefix)
	}
	var out []byte
	for _, frame := range frames[:len(frames)-1] {
		if len(frame.data) < ipc.FileSessionPrefix || len(frame.data) > ipc.FileSessionPrefix+ipc.MaxFileChunk {
			t.Fatalf("file frame payload = %d bytes, outside the kind 6 window", len(frame.data))
		}
		if got := binary.LittleEndian.Uint64(frame.data[:ipc.FileSessionPrefix]); got != wantSession {
			t.Fatalf("frame session number = %d, want %d", got, wantSession)
		}
		out = append(out, frame.data[ipc.FileSessionPrefix:]...)
	}
	return out
}

// waitControlAction polls the sink for a session.control event with the given
// action, returning its decoded payload.
func waitControlAction(t *testing.T, sink *fakeSink, role, action string) map[string]any {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		for _, ev := range sink.findEvents(role, "session.control") {
			payload, ok := ev.data.(map[string]any)
			if !ok {
				continue
			}
			if got, _ := payload["action"].(string); got == action {
				return payload
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s session.control action=%q", role, action)
	return nil
}

// TestControllerFileSendFlowOverQUIC drives the complete controller path with
// two real managers: file_send is forwarded to the host, file_accept is
// forwarded back to the controller, the controller opens the stream, chunks
// reach the host's IPC sink, and file_done closes the transfer.
func TestControllerFileSendFlowOverQUIC(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	uiSess, hostSess, hostID := newControlPayloadPair(t, ctx, true)
	_, uiID := newTestIdentities(t)
	uiSink := &fakeSink{}
	hostSink := &fakeSink{}
	uiMgr := New(ctx, punch.Sockets{}, nil, uiID, uiSink, newDiscardLogger(), "")
	defer uiMgr.Close()
	hostMgr := New(ctx, punch.Sockets{}, nil, hostID, hostSink, newDiscardLogger(), "")
	defer hostMgr.Close()

	uiEntry := &entry{id: "940", number: 940, role: ipc.UI}
	if err := uiMgr.add(uiEntry); err != nil {
		t.Fatal(err)
	}
	uiEntry.state = Connected
	uiEntry.link = uiSess
	uiMgr.workersForLink(uiEntry, uiSess, make(chan error, 4))

	hostEntry := &entry{id: "940", number: 940, role: ipc.Host}
	if err := hostMgr.add(hostEntry); err != nil {
		t.Fatal(err)
	}
	hostEntry.state = Connected
	hostEntry.link = hostSess
	hostMgr.workersForLink(hostEntry, hostSess, make(chan error, 4))

	if err := uiMgr.SendControl(ipc.UI, uiEntry.id, json.RawMessage(
		`{"action":"file_send","transfer_id":"t6","name":"report.pdf","size":11,"sha256":"`+sessionFileSHA256+`"}`)); err != nil {
		t.Fatalf("SendControl(file_send): %v", err)
	}
	sent := waitControlAction(t, hostSink, ipc.Host, "file_send")
	if sent["transfer_id"] != "t6" || sent["session_id"] != uiEntry.id {
		t.Fatalf("host file_send payload = %+v", sent)
	}

	if err := hostMgr.SendControl(ipc.Host, hostEntry.id,
		json.RawMessage(`{"action":"file_accept","transfer_id":"t6"}`)); err != nil {
		t.Fatalf("SendControl(file_accept): %v", err)
	}
	accepted := waitControlAction(t, uiSink, ipc.UI, "file_accept")
	if accepted["transfer_id"] != "t6" {
		t.Fatalf("controller file_accept payload = %+v", accepted)
	}

	sender, err := uiMgr.OpenFileStream(uiEntry.id)
	if err != nil {
		t.Fatalf("OpenFileStream: %v", err)
	}
	if err := sender.WriteChunk([]byte("hello file")); err != nil {
		t.Fatalf("WriteChunk: %v", err)
	}
	if err := sender.CloseWrite(); err != nil {
		t.Fatalf("CloseWrite: %v", err)
	}
	frames := waitFileFrames(t, hostSink, 10*time.Second)
	if got := filePayload(t, frames, hostEntry.number); !bytes.Equal(got, []byte("hello file")) {
		t.Fatalf("host received %q, want hello file", got)
	}

	if err := hostMgr.SendControl(ipc.Host, hostEntry.id,
		json.RawMessage(`{"action":"file_done","transfer_id":"t6","ok":true,"saved_name":"report.pdf"}`)); err != nil {
		t.Fatalf("SendControl(file_done): %v", err)
	}
	done := waitControlAction(t, uiSink, ipc.UI, "file_done")
	if done["ok"] != true || done["transfer_id"] != "t6" {
		t.Fatalf("controller file_done payload = %+v", done)
	}
}

// TestHostFileAcceptArmsStreamAndDeliversChunks drives the whole host path:
// file_accept from the local host arms the accept loop, the controller opens
// the stream, and every chunk reaches the IPC sink as kind 6 with the session
// number prefix followed by one empty EOF frame.
func TestHostFileAcceptArmsStreamAndDeliversChunks(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	uiSess, hostSess, hostID := newControlPayloadPair(t, ctx, true)
	sink := &fakeSink{}
	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	e := &entry{id: "931", number: 931, role: ipc.Host}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected
	e.link = hostSess
	m.workersForLink(e, hostSess, make(chan error, 4))

	if err := m.SendControl(ipc.Host, e.id, json.RawMessage(`{"action":"file_accept","transfer_id":"t1"}`)); err != nil {
		t.Fatalf("SendControl(file_accept): %v", err)
	}
	if !hostSess.FileExpectationPending() {
		t.Fatal("file_accept did not arm the host file stream")
	}

	sender, err := uiSess.OpenFileStream()
	if err != nil {
		t.Fatalf("OpenFileStream: %v", err)
	}
	data := bytes.Repeat([]byte("nyadesk-file"), 12000) // 144 KB
	for off := 0; off < len(data); off += 40000 {
		end := off + 40000
		if end > len(data) {
			end = len(data)
		}
		if err := sender.WriteChunk(data[off:end]); err != nil {
			t.Fatalf("WriteChunk(%d:%d): %v", off, end, err)
		}
	}
	if err := sender.CloseWrite(); err != nil {
		t.Fatalf("CloseWrite: %v", err)
	}

	frames := waitFileFrames(t, sink, 10*time.Second)
	if got := filePayload(t, frames, e.number); !bytes.Equal(got, data) {
		t.Fatalf("delivered %d bytes, want %d", len(got), len(data))
	}
}

// TestHostFileStreamWithoutAcceptIsClosed pins the anti-abuse rule at the
// manager level and proves the accept loop keeps working afterwards.
func TestHostFileStreamWithoutAcceptIsClosed(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	uiSess, hostSess, hostID := newControlPayloadPair(t, ctx, true)
	sink := &fakeSink{}
	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	e := &entry{id: "932", number: 932, role: ipc.Host}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected
	e.link = hostSess
	m.workersForLink(e, hostSess, make(chan error, 4))

	rogue, err := uiSess.OpenFileStream()
	if err != nil {
		t.Fatalf("OpenFileStream: %v", err)
	}
	_ = rogue.WriteChunk([]byte("junk"))
	_ = rogue.CloseWrite()
	time.Sleep(400 * time.Millisecond)
	if frames := sink.findFrames(ipc.Host, ipc.File); len(frames) != 0 {
		t.Fatalf("stream without file_accept delivered %d file frames", len(frames))
	}

	if err := m.SendControl(ipc.Host, e.id, json.RawMessage(`{"action":"file_accept","transfer_id":"t2"}`)); err != nil {
		t.Fatalf("SendControl(file_accept): %v", err)
	}
	good, err := uiSess.OpenFileStream()
	if err != nil {
		t.Fatalf("second OpenFileStream: %v", err)
	}
	if err := good.WriteChunk([]byte("legit")); err != nil {
		t.Fatalf("WriteChunk: %v", err)
	}
	if err := good.CloseWrite(); err != nil {
		t.Fatalf("CloseWrite: %v", err)
	}
	frames := waitFileFrames(t, sink, 10*time.Second)
	if got := filePayload(t, frames, e.number); !bytes.Equal(got, []byte("legit")) {
		t.Fatalf("delivered %q, want legit", got)
	}
}

// TestFileControlRequiresControlPermission pins §2.6 permission checks in both
// directions: the host cannot arm an accept, inbound file_send never reaches
// the local host, and neither manager opens a controller file stream.
func TestFileControlRequiresControlPermission(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	uiSess, hostSess, hostID := newControlPayloadPair(t, ctx, false)
	_, uiID := newTestIdentities(t)
	hostSink := &fakeSink{}
	uiSink := &fakeSink{}
	hostMgr := New(ctx, punch.Sockets{}, nil, hostID, hostSink, newDiscardLogger(), "")
	defer hostMgr.Close()
	uiMgr := New(ctx, punch.Sockets{}, nil, uiID, uiSink, newDiscardLogger(), "")
	defer uiMgr.Close()

	hostEntry := &entry{id: "933", number: 933, role: ipc.Host}
	if err := hostMgr.add(hostEntry); err != nil {
		t.Fatal(err)
	}
	hostEntry.state = Connected
	hostEntry.link = hostSess
	hostMgr.workersForLink(hostEntry, hostSess, make(chan error, 4))

	uiEntry := &entry{id: "933", number: 933, role: ipc.UI, viewOnly: true}
	if err := uiMgr.add(uiEntry); err != nil {
		t.Fatal(err)
	}
	uiEntry.state = Connected
	uiEntry.link = uiSess
	uiMgr.workersForLink(uiEntry, uiSess, make(chan error, 4))

	if err := hostMgr.SendControl(ipc.Host, hostEntry.id,
		json.RawMessage(`{"action":"file_accept","transfer_id":"t3"}`)); err == nil {
		t.Fatal("file_accept on a session without control permission was not rejected")
	}
	if hostSess.FileExpectationPending() {
		t.Fatal("file_accept armed the stream on a session without control permission")
	}
	if err := uiSess.SendControl(json.RawMessage(`{"action":"file_send","transfer_id":"t3","size":1}`)); err != nil {
		t.Fatalf("SendControl(file_send): %v", err)
	}
	time.Sleep(500 * time.Millisecond)
	if events := hostSink.findEvents(ipc.Host, "session.control"); len(events) != 0 {
		t.Fatalf("file_send without control permission reached the host: %+v", events[0])
	}
	if _, err := uiMgr.OpenFileStream(uiEntry.id); err == nil {
		t.Fatal("OpenFileStream succeeded on a view-only session")
	}
	if _, err := hostMgr.OpenFileStream(hostEntry.id); err == nil {
		t.Fatal("OpenFileStream succeeded on a host-role entry")
	}
	if _, err := uiSess.OpenFileStream(); !errors.Is(err, quicx.ErrFileUnavailable) {
		t.Fatalf("view-only QUIC OpenFileStream = %v, want ErrFileUnavailable", err)
	}
}

// TestHostFileCancelAbortsStream pins cancellation cleanup: file_cancel aborts
// the stream being read (no EOF frame) and a fresh accept/transfer still works.
func TestHostFileCancelAbortsStream(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	uiSess, hostSess, hostID := newControlPayloadPair(t, ctx, true)
	sink := &fakeSink{}
	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	e := &entry{id: "934", number: 934, role: ipc.Host}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected
	e.link = hostSess
	m.workersForLink(e, hostSess, make(chan error, 4))

	if err := m.SendControl(ipc.Host, e.id, json.RawMessage(`{"action":"file_accept","transfer_id":"t4"}`)); err != nil {
		t.Fatal(err)
	}
	sender, err := uiSess.OpenFileStream()
	if err != nil {
		t.Fatalf("OpenFileStream: %v", err)
	}
	if err := sender.WriteChunk([]byte("partial-data")); err != nil {
		t.Fatalf("WriteChunk: %v", err)
	}
	// Wait until the host has actually started reading the stream.
	deadline := time.Now().Add(5 * time.Second)
	for len(sink.findFrames(ipc.Host, ipc.File)) == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if len(sink.findFrames(ipc.Host, ipc.File)) == 0 {
		t.Fatal("host never started reading the file stream")
	}
	if err := m.SendControl(ipc.Host, e.id, json.RawMessage(`{"action":"file_cancel","transfer_id":"t4"}`)); err != nil {
		t.Fatalf("SendControl(file_cancel): %v", err)
	}
	sender.Abort()
	time.Sleep(300 * time.Millisecond)
	frames := sink.findFrames(ipc.Host, ipc.File)
	if len(frames) > 0 && len(frames[len(frames)-1].data) == ipc.FileSessionPrefix {
		t.Fatal("cancelled transfer still emitted an EOF frame")
	}
	beforeCancel := len(frames)

	// A new transfer after the cancellation goes through.
	if err := m.SendControl(ipc.Host, e.id, json.RawMessage(`{"action":"file_accept","transfer_id":"t5"}`)); err != nil {
		t.Fatal(err)
	}
	second, err := uiSess.OpenFileStream()
	if err != nil {
		t.Fatalf("second OpenFileStream: %v", err)
	}
	if err := second.WriteChunk([]byte("after-cancel")); err != nil {
		t.Fatalf("WriteChunk: %v", err)
	}
	if err := second.CloseWrite(); err != nil {
		t.Fatalf("CloseWrite: %v", err)
	}
	frames = waitFileFrames(t, sink, 10*time.Second)
	if beforeCancel > len(frames) {
		t.Fatalf("file frames shrank from %d to %d", beforeCancel, len(frames))
	}
	if got := filePayload(t, frames[beforeCancel:], e.number); !bytes.Equal(got, []byte("after-cancel")) {
		t.Fatalf("delivered %q, want after-cancel", got)
	}
}
