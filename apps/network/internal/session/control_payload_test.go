package session

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
)

// controlRejectLog records slog output so control-body rejections can be proven
// observable instead of silently dropped.
type controlRejectLog struct {
	mu      sync.Mutex
	records []slog.Record
}

func (h *controlRejectLog) Enabled(context.Context, slog.Level) bool { return true }

func (h *controlRejectLog) Handle(_ context.Context, r slog.Record) error {
	h.mu.Lock()
	h.records = append(h.records, r.Clone())
	h.mu.Unlock()
	return nil
}

func (h *controlRejectLog) WithAttrs([]slog.Attr) slog.Handler { return h }
func (h *controlRejectLog) WithGroup(string) slog.Handler      { return h }

// controlRejections counts control-body rejections regardless of which layer
// reported them (the quicx dispatch point or the session control callback).
func (h *controlRejectLog) controlRejections() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	n := 0
	for _, r := range h.records {
		if r.Level >= slog.LevelWarn && strings.Contains(r.Message, "control payload") {
			n++
		}
	}
	return n
}

// TestControlPayloadNullDoesNotPanic pins the process-level crash this change
// fixes: a peer that sends the literal JSON null as a control body decoded to a
// nil map, and the following payload["session_id"] assignment panicked inside a
// session worker goroutine that has no recover.
func TestControlPayloadNullDoesNotPanic(t *testing.T) {
	t.Run("legacy_nil_map_assignment_panics", func(t *testing.T) {
		// Reproduces the pre-fix forward.go sequence exactly.
		defer func() {
			r := recover()
			if r == nil {
				t.Fatal("expected assignment to a nil map to panic (this is the crash being fixed)")
			}
			if !strings.Contains(fmt.Sprint(r), "assignment to entry in nil map") {
				t.Fatalf("panic = %v, want nil-map assignment panic", r)
			}
		}()
		var payload map[string]any
		if err := json.Unmarshal([]byte(`null`), &payload); err != nil {
			t.Fatalf("json.Unmarshal(null) err = %v, want nil error (the nil map is the hazard)", err)
		}
		if payload != nil {
			t.Fatalf("json.Unmarshal(null) produced %v, want a nil map", payload)
		}
		payload["session_id"] = "802"
	})

	// The guarded decode reports an error for every non-object body instead of
	// handing back a map that panics on assignment.
	for name, raw := range map[string]string{
		"null":   `null`,
		"array":  `[]`,
		"string": `"str"`,
		"number": `123`,
	} {
		name, raw := name, raw
		t.Run("guarded_decode_rejects_"+name, func(t *testing.T) {
			payload, err := quicx.ParseControlObject(json.RawMessage(raw))
			if err == nil {
				t.Fatalf("ParseControlObject(%s) = %v, want an error", raw, payload)
			}
			if !errors.Is(err, quicx.ErrControlNotObject) {
				t.Fatalf("ParseControlObject(%s) err = %v, want ErrControlNotObject", raw, err)
			}
			if payload != nil {
				t.Fatalf("payload = %v, want nil for a rejected body", payload)
			}
		})
	}
}

// newControlPayloadPair wires two loopback QUIC peers and authorizes a session
// with the requested control grant, so the returned client session is the UI
// side of a live link.
func newControlPayloadPair(t *testing.T, ctx context.Context, allowControl bool) (uiSess, hostSess *quicx.Session, hostID *device.Identity) {
	t.Helper()
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	newPeer := func() (*quicx.Transport, *device.Identity, netip.AddrPort) {
		t.Helper()
		id, err := device.Load(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		socket, err := punch.Listen("ipv4", 0)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(socket.Close)
		sockets := punch.Sockets{IPv4: socket}
		tr, err := quicx.New(ctx, sockets, id)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(tr.Close)
		for _, candidate := range sockets.Gather(ctx, nil) {
			if addr, err := punch.CandidateAddr(candidate); err == nil && addr.Addr().IsLoopback() {
				return tr, id, addr
			}
		}
		t.Fatal("missing IPv4 loopback candidate")
		return nil, nil, netip.AddrPort{}
	}

	uiTransport, uiID, _ := newPeer()
	hostTransport, hostID, addr := newPeer()
	peer := func(id *device.Identity) quicx.PeerIdentity {
		return quicx.PeerIdentity{ID: id.ID, DeviceFingerprint: id.Fingerprint, CertFingerprint: device.CertFingerprint(id.Public)}
	}

	pending, stop := hostTransport.Expect("802", peer(uiID))
	t.Cleanup(stop)
	conn, err := uiTransport.Dial(ctx, addr, "802", peer(hostID))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.CloseWithError(0, "test ended") })

	hostCh := make(chan *quicx.Session, 1)
	errCh := make(chan error, 1)
	go func() {
		h, err := pending.Accept(ctx)
		if err != nil {
			errCh <- err
			return
		}
		s, err := quicx.AuthorizeHost(ctx, h, quicx.Permission{View: true, Control: allowControl}, "", "")
		if err != nil {
			errCh <- err
			return
		}
		hostCh <- s
	}()

	ui, err := quicx.AuthorizeClient(ctx, conn, "802", "", !allowControl)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case hs := <-hostCh:
		return ui, hs, hostID
	case err := <-errCh:
		t.Fatal(err)
	case <-ctx.Done():
		t.Fatal("timed out authorizing the control payload test session")
	}
	return nil, nil, nil
}

// TestRejectedControlBodyDoesNotAdvanceSession drives the real forward.go control
// callback over a live QUIC link: null/array/string/number/oversized bodies must
// not reach the sink, must not close the session, and must be logged; a valid
// object must still be delivered with its fields intact plus session_id.
func TestRejectedControlBodyDoesNotAdvanceSession(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	// The dispatch point logs through the quicx component logger, which snapshots
	// slog.Default() when the session is created, so install the recorder first.
	logs := &controlRejectLog{}
	previousLogger := slog.Default()
	slog.SetDefault(slog.New(logs))
	t.Cleanup(func() { slog.SetDefault(previousLogger) })

	uiSess, hostSess, hostID := newControlPayloadPair(t, ctx, false)
	sink := &fakeSink{}
	uiID, err := device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	m := New(ctx, punch.Sockets{}, nil, uiID, sink, slog.New(logs), "")
	defer m.Close()

	e := &entry{id: "802", number: 802, role: ipc.UI, peer: hostID.ID}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected
	e.link = uiSess
	m.workersForLink(e, uiSess, make(chan error, 3))

	invalid := []json.RawMessage{
		json.RawMessage(`null`),
		json.RawMessage(`[]`),
		json.RawMessage(`"str"`),
		json.RawMessage(`123`),
		json.RawMessage(strings.Repeat("9", 200<<10)), // oversized non-object, sent as control_z
	}
	for _, raw := range invalid {
		if err := hostSess.SendControl(raw); err != nil {
			t.Fatalf("SendControl(%d bytes) failed: %v", len(raw), err)
		}
	}

	time.Sleep(600 * time.Millisecond)

	if events := sink.findEvents(ipc.UI, "session.control"); len(events) != 0 {
		t.Fatalf("rejected control bodies advanced the session: %d sink event(s), first %+v", len(events), events[0])
	}
	if n := logs.controlRejections(); n != len(invalid) {
		t.Fatalf("rejection warnings = %d, want %d (rejections must be observable)", n, len(invalid))
	}
	if err := uiSess.Conn.Context().Err(); err != nil {
		t.Fatalf("link was terminated by an invalid control body: %v", err)
	}
	m.mu.Lock()
	state := e.state
	m.mu.Unlock()
	if state != Connected {
		t.Fatalf("session state = %s, want connected", state)
	}

	// Valid bodies keep working with unchanged field behaviour.
	valid := json.RawMessage(`{"action":"quality","value":"high","screen":1}`)
	if err := hostSess.SendControl(valid); err != nil {
		t.Fatalf("SendControl(valid): %v", err)
	}
	deadline := time.Now().Add(5 * time.Second)
	var events []recordedEvent
	for time.Now().Before(deadline) {
		if events = sink.findEvents(ipc.UI, "session.control"); len(events) > 0 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if len(events) != 1 {
		t.Fatalf("session.control events = %d, want 1 for the valid body", len(events))
	}
	payload, ok := events[0].data.(map[string]any)
	if !ok {
		t.Fatalf("session.control payload type = %T, want map[string]any", events[0].data)
	}
	if payload["session_id"] != "802" {
		t.Fatalf("session_id = %v, want 802", payload["session_id"])
	}
	if payload["action"] != "quality" || payload["value"] != "high" {
		t.Fatalf("payload fields changed: %+v", payload)
	}
	if screen, ok := payload["screen"].(float64); !ok || screen != 1 {
		t.Fatalf("payload screen = %v, want 1", payload["screen"])
	}
}
