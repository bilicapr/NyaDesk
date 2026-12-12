package session

import (
	"context"
	"encoding/json"
	"log/slog"
	"reflect"
	"testing"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
)

// TestControlRevokedLatchStopsInput pins W-N7: a local control_revoked must
// close the input path immediately (view-only latch + permission event) and
// keep the session alive, instead of leaving net forwarding input until the
// host happens to drop the stream.
func TestControlRevokedLatchStopsInput(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	uiSess, _, hostID := newControlPayloadPair(t, ctx, true)

	sink := &fakeSink{}
	uiID, err := device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	m := New(ctx, punch.Sockets{}, nil, uiID, sink, slog.Default(), "")
	defer m.Close()

	e := &entry{id: "802", number: 802, role: ipc.UI, peer: hostID.ID}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected
	e.link = uiSess
	// Deliberately skip workersForLink: without a writeInputLoop consumer the
	// ingress queue is observable, which is what this test pins down.

	// The grant is live: an input event is accepted before the revocation.
	accepted := json.RawMessage(`{"session_id":"802","event":{"kind":"key","code":65,"down":true}}`)
	m.Frame(ipc.UI, ipc.Input, accepted)
	select {
	case <-e.input:
	case <-time.After(time.Second):
		t.Fatal("input was not queued before control_revoked")
	}

	if err := m.SendControl(ipc.UI, "802", json.RawMessage(`{"action":"control_revoked"}`)); err != nil {
		t.Fatalf("SendControl(control_revoked): %v", err)
	}

	m.mu.Lock()
	revoked := e.controlRevoked.Load()
	viewOnly := e.viewOnly
	m.mu.Unlock()
	if !revoked || !viewOnly {
		t.Fatalf("after revocation: controlRevoked=%v viewOnly=%v, want both true", revoked, viewOnly)
	}

	perms := sink.findEvents(ipc.UI, "session.permission")
	if len(perms) != 1 {
		t.Fatalf("session.permission events = %d, want 1", len(perms))
	}
	pv := reflect.ValueOf(perms[0].data)
	if !pv.FieldByName("View").Bool() {
		t.Fatal("permission event dropped View")
	}
	if pv.FieldByName("Control").Bool() {
		t.Fatal("permission event still grants Control after revocation")
	}

	// New input is dropped at the ingress gate.
	m.Frame(ipc.UI, ipc.Input, accepted)
	select {
	case qi := <-e.input:
		t.Fatalf("input queued after control_revoked: %+v", qi)
	case <-time.After(100 * time.Millisecond):
	}

	// Encoder reconfiguration is still denied on the latched view-only session.
	if err := m.SendControl(ipc.UI, "802", json.RawMessage(`{"action":"quality","value":"high"}`)); err == nil {
		t.Fatal("quality after revocation was not denied")
	}

	// Key-frame requests remain available to viewers so a view-only session can
	// recover its first frame after connect/rotate; an immediate repeat is
	// metered at the manager (dropped quietly, never forwarded).
	if err := m.SendControl(ipc.UI, "802", json.RawMessage(`{"action":"force_idr"}`)); err != nil {
		t.Fatalf("view-level force_idr denied: %v", err)
	}
	if err := m.SendControl(ipc.UI, "802", json.RawMessage(`{"action":"force_idr"}`)); err != nil {
		t.Fatalf("rate-limited force_idr must be dropped quietly, got %v", err)
	}

	// The revocation does not tear the session down: video keeps flowing.
	if err := uiSess.Conn.Context().Err(); err != nil {
		t.Fatalf("link terminated by control_revoked: %v", err)
	}
	m.mu.Lock()
	state := e.state
	m.mu.Unlock()
	if state != Connected {
		t.Fatalf("session state = %s, want connected", state)
	}
}
