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
	"nyadesk/net/internal/quicx"
)

const inboundGuardSessionID = "803"

// testHostInbound wires a real loopback QUIC link as a Host-role session and
// starts its workers so inbound control frames are processed exactly as in
// production. The returned peer session is the controller side used to send.
func testHostInbound(t *testing.T, ctx context.Context, allowControl bool) (*Manager, *entry, *fakeSink, *quicx.Session, *quicx.Session) {
	t.Helper()
	uiSess, hostSess, hostID := newControlPayloadPair(t, ctx, allowControl)
	sink := &fakeSink{}
	uiID, err := device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	m := New(ctx, punch.Sockets{}, nil, uiID, sink, slog.Default(), "")
	t.Cleanup(m.Close)
	e := &entry{id: inboundGuardSessionID, number: 803, role: ipc.Host, peer: hostID.ID}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected
	e.link = hostSess
	m.workersForLink(e, hostSess, make(chan error, 3))
	return m, e, sink, uiSess, hostSess
}

func waitForCondition(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

func controlActionsIn(events []recordedEvent) []string {
	var out []string
	for _, ev := range events {
		payload, _ := ev.data.(map[string]any)
		action, _ := payload["action"].(string)
		out = append(out, action)
	}
	return out
}

// F-06: inbound control-class actions from a view-only peer must never reach
// the local host. force_idr is view-level and must still be forwarded, and a
// control-granted peer keeps full access to every action.
func TestInboundControlClassRequiresControl(t *testing.T) {
	controlClass := []string{"quality", "screen", "list_monitors", "clipboard", "clipboard_sync", "lock_on_disconnect", "lock_screen", "monitor_power"}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	_, _, sink, uiSess, _ := testHostInbound(t, ctx, false)

	for i, action := range controlClass {
		body, _ := json.Marshal(map[string]any{"action": action})
		if err := uiSess.SendControl(body); err != nil {
			t.Fatalf("SendControl(%s): %v", action, err)
		}
		// force_idr is a view-level barrier: once it is forwarded, the earlier
		// control-class frame has been fully processed by the host callback.
		if err := uiSess.SendControl(json.RawMessage(`{"action":"force_idr"}`)); err != nil {
			t.Fatalf("SendControl(force_idr): %v", err)
		}
		want := i + 1
		waitForCondition(t, "force_idr forwarded", func() bool {
			return len(sink.findEvents(ipc.Host, "session.control")) >= want
		})
	}
	events := sink.findEvents(ipc.Host, "session.control")
	got := controlActionsIn(events)
	if len(got) != len(controlClass) {
		t.Fatalf("host received actions %v, want only %d force_idr", got, len(controlClass))
	}
	for _, action := range got {
		if action != "force_idr" {
			t.Fatalf("view-only peer reached host with control action %q (all: %v)", action, got)
		}
	}
	for _, ev := range events {
		payload := ev.data.(map[string]any)
		if payload["session_id"] != inboundGuardSessionID {
			t.Fatalf("forwarded payload lost session id: %+v", payload)
		}
	}
}

func TestInboundControlClassForwardedWithControl(t *testing.T) {
	controlClass := []string{"quality", "screen", "list_monitors", "clipboard", "clipboard_sync", "lock_on_disconnect", "lock_screen", "monitor_power"}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	_, _, sink, uiSess, _ := testHostInbound(t, ctx, true)

	for _, action := range controlClass {
		body, _ := json.Marshal(map[string]any{"action": action})
		if err := uiSess.SendControl(body); err != nil {
			t.Fatalf("SendControl(%s): %v", action, err)
		}
	}
	want := len(controlClass)
	waitForCondition(t, "all control-class actions forwarded", func() bool {
		return len(sink.findEvents(ipc.Host, "session.control")) >= want
	})
	got := map[string]int{}
	for _, action := range controlActionsIn(sink.findEvents(ipc.Host, "session.control")) {
		got[action]++
	}
	for _, action := range controlClass {
		if got[action] != 1 {
			t.Fatalf("action %q forwarded %d times, want 1 (all: %v)", action, got[action], got)
		}
	}
}

func permissionEvent(t *testing.T, sink *fakeSink, role string) []recordedEvent {
	t.Helper()
	return sink.findEvents(role, "session.permission")
}

func assertRevokedPermission(t *testing.T, ev recordedEvent) {
	t.Helper()
	v := reflect.ValueOf(ev.data)
	if v.FieldByName("View").Bool() != true {
		t.Fatal("permission event dropped View")
	}
	if v.FieldByName("Control").Bool() != false {
		t.Fatal("permission event still grants Control after inbound revocation")
	}
}

// F-15: an inbound control_revoked from the controller must latch on the host,
// abort the pending file stream and emit session.permission exactly once.
func TestInboundControlRevokedLatchesHostAndAbortsFile(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	m, e, sink, uiSess, hostSess := testHostInbound(t, ctx, true)

	if err := hostSess.ExpectFileStream(); err != nil {
		t.Fatalf("ExpectFileStream: %v", err)
	}
	if !hostSess.FileExpectationPending() {
		t.Fatal("file expectation was not registered")
	}

	if err := uiSess.SendControl(json.RawMessage(`{"action":"control_revoked"}`)); err != nil {
		t.Fatalf("SendControl(control_revoked): %v", err)
	}
	waitForCondition(t, "host latched control_revoked", func() bool {
		return e.controlRevoked.Load() && len(permissionEvent(t, sink, ipc.Host)) == 1
	})
	assertRevokedPermission(t, permissionEvent(t, sink, ipc.Host)[0])
	if hostSess.FileExpectationPending() {
		t.Fatal("inbound control_revoked did not abort the pending file stream")
	}
	m.mu.Lock()
	state := e.state
	m.mu.Unlock()
	if state != Connected {
		t.Fatalf("host session state = %s after revocation, want connected", state)
	}

	// A duplicate revocation is idempotent; force_idr after it is a barrier.
	if err := uiSess.SendControl(json.RawMessage(`{"action":"control_revoked"}`)); err != nil {
		t.Fatalf("second SendControl(control_revoked): %v", err)
	}
	if err := uiSess.SendControl(json.RawMessage(`{"action":"force_idr"}`)); err != nil {
		t.Fatalf("SendControl(force_idr): %v", err)
	}
	waitForCondition(t, "force_idr forwarded after revocation", func() bool {
		return len(sink.findEvents(ipc.Host, "session.control")) >= 1
	})
	if n := len(permissionEvent(t, sink, ipc.Host)); n != 1 {
		t.Fatalf("session.permission events = %d after duplicate revocation, want 1", n)
	}
}

// F-15 (UI side): a host-issued control_revoked latches the UI to view-only and
// notifies its local UI with the downgraded permission.
func TestInboundControlRevokedLatchesUI(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	uiSess, hostSess, hostID := newControlPayloadPair(t, ctx, true)
	sink := &fakeSink{}
	uiID, err := device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	m := New(ctx, punch.Sockets{}, nil, uiID, sink, slog.Default(), "")
	t.Cleanup(m.Close)
	e := &entry{id: "804", number: 804, role: ipc.UI, peer: hostID.ID}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected
	e.link = uiSess
	m.workersForLink(e, uiSess, make(chan error, 3))

	if err := hostSess.SendControl(json.RawMessage(`{"action":"control_revoked"}`)); err != nil {
		t.Fatalf("SendControl(control_revoked): %v", err)
	}
	waitForCondition(t, "UI latched control_revoked", func() bool {
		return e.controlRevoked.Load() && len(permissionEvent(t, sink, ipc.UI)) == 1
	})
	m.mu.Lock()
	viewOnly := e.viewOnly
	m.mu.Unlock()
	if !viewOnly {
		t.Fatal("inbound control_revoked did not latch UI viewOnly")
	}
	assertRevokedPermission(t, permissionEvent(t, sink, ipc.UI)[0])
}

// F-30: after the local user approves a desktop-auth session, the generic
// awaitApproval timer must not reject it while the native desktop prompt runs.
func TestDesktopAuthApproveCancelsApprovalTimeout(t *testing.T) {
	old := approvalTimeout
	approvalTimeout = 40 * time.Millisecond
	defer func() { approvalTimeout = old }()

	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	m := New(t.Context(), punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	t.Cleanup(m.Close)
	e := &entry{id: "1050", number: 1050, role: ipc.Host, peer: callerID.ID,
		desktopAuth: true, desktopControl: true, uiNotified: true, signaler: sig}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		m.awaitApproval(e)
		close(done)
	}()
	if err := m.Approve("1050", quicx.Permission{View: true, Control: true}); err != nil {
		t.Fatalf("Approve: %v", err)
	}
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("awaitApproval did not return after local approval")
	}
	// Wait well past the original timeout: nothing may reject the session.
	time.Sleep(150 * time.Millisecond)

	m.mu.Lock()
	state := e.state
	approved := e.approval
	local := e.localApproval
	m.mu.Unlock()
	if state != Connecting || approved || local == nil {
		t.Fatalf("after Approve+timeout: state=%s approval=%v localApproval=%v, want Connecting/false/non-nil", state, approved, local)
	}
	if got := sig.list(); len(got) != 0 {
		t.Fatalf("awaitApproval sent signals after approval: %+v", got)
	}
	if events := sink.findEvents(ipc.Host, "session.state"); len(events) != 1 {
		t.Fatalf("host session.state events = %d, want only the initial Connecting event: %+v", len(events), events)
	}
	// A later explicit Reject is also refused once the local user approved.
	if err := m.Reject("1050", "late reject"); err == nil {
		t.Fatal("Reject succeeded after local approval")
	}
}

// F-30 guard: the timer still rejects a desktop-auth session that nobody
// approved, so moving the decision point did not disable the timeout.
func TestDesktopAuthWithoutDecisionStillTimesOut(t *testing.T) {
	old := approvalTimeout
	approvalTimeout = 40 * time.Millisecond
	defer func() { approvalTimeout = old }()

	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	m := New(t.Context(), punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	t.Cleanup(m.Close)
	e := &entry{id: "1051", number: 1051, role: ipc.Host, peer: callerID.ID,
		desktopAuth: true, desktopControl: true, uiNotified: true, signaler: sig}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		m.awaitApproval(e)
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("awaitApproval did not time out")
	}
	waitForCondition(t, "session failed after approval timeout", func() bool {
		m.mu.Lock()
		defer m.mu.Unlock()
		return e.state == Failed
	})
	sent := sig.list()
	if len(sent) != 1 || sent[0].payload.Kind != "reject" || sent[0].payload.Reason != "local approval timed out" {
		t.Fatalf("expected one timeout reject signal, got %+v", sent)
	}
}
