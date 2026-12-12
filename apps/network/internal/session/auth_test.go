package session

import (
	"context"
	"io"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

type recordedSignal struct {
	to      string
	payload signal.Payload
}

type fakeSignaler struct {
	mu   sync.Mutex
	sent []recordedSignal
	ch   chan recordedSignal
}

func newFakeSignaler() *fakeSignaler {
	return &fakeSignaler{ch: make(chan recordedSignal, 8)}
}

func (f *fakeSignaler) Send(_ context.Context, to string, p signal.Payload) error {
	f.mu.Lock()
	f.sent = append(f.sent, recordedSignal{to: to, payload: p})
	f.mu.Unlock()
	select {
	case f.ch <- recordedSignal{to: to, payload: p}:
	default:
	}
	return nil
}

func (f *fakeSignaler) list() []recordedSignal {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]recordedSignal, len(f.sent))
	copy(out, f.sent)
	return out
}

type recordedEvent struct {
	role string
	name string
	data any
}

type recordedFrame struct {
	role string
	kind byte
	data []byte
}

type fakeSink struct {
	mu     sync.Mutex
	events []recordedEvent
	frames []recordedFrame
}

func (s *fakeSink) Event(role, name string, data any) {
	s.mu.Lock()
	s.events = append(s.events, recordedEvent{role: role, name: name, data: data})
	s.mu.Unlock()
}

func (s *fakeSink) Broadcast(role string, kind byte, data []byte) {
	s.mu.Lock()
	s.frames = append(s.frames, recordedFrame{role: role, kind: kind, data: append([]byte(nil), data...)})
	s.mu.Unlock()
}

func (s *fakeSink) findFrames(role string, kind byte) []recordedFrame {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []recordedFrame
	for _, frame := range s.frames {
		if (role == "" || frame.role == role) && frame.kind == kind {
			out = append(out, frame)
		}
	}
	return out
}

func (s *fakeSink) findEvents(role, name string) []recordedEvent {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []recordedEvent
	for _, ev := range s.events {
		if (role == "" || ev.role == role) && ev.name == name {
			out = append(out, ev)
		}
	}
	return out
}

func newTestIdentities(t *testing.T) (hostID, callerID *device.Identity) {
	t.Helper()
	var err error
	hostID, err = device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	callerID, err = device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return hostID, callerID
}

func newDiscardLogger() *slog.Logger {
	return slog.New(slog.NewTextHandler(io.Discard, nil))
}

func TestPickPublicIP(t *testing.T) {
	cases := []struct {
		name       string
		candidates []signal.Candidate
		want       string
	}{
		{
			name: "prefers srflx over host",
			candidates: []signal.Candidate{
				{Addr: "127.0.0.1:5000", Family: "ipv4", Type: "host"},
				{Addr: "192.168.1.10:5000", Family: "ipv4", Type: "host"},
				{Addr: "203.0.113.55:44123", Family: "ipv4", Type: "srflx"},
			},
			want: "203.0.113.55",
		},
		{
			name: "falls back to first non-loopback host",
			candidates: []signal.Candidate{
				{Addr: "127.0.0.1:5000", Family: "ipv4", Type: "host"},
				{Addr: "[::1]:5000", Family: "ipv6", Type: "host"},
				{Addr: "10.0.0.42:5000", Family: "ipv4", Type: "host"},
			},
			want: "10.0.0.42",
		},
		{
			name: "ipv6 srflx strips brackets and port",
			candidates: []signal.Candidate{
				{Addr: "[2001:db8::9]:12345", Family: "ipv6", Type: "srflx"},
			},
			want: "2001:db8::9",
		},
		{
			name: "loopback only returns empty",
			candidates: []signal.Candidate{
				{Addr: "127.0.0.1:5000", Family: "ipv4", Type: "host"},
				{Addr: "[::1]:5000", Family: "ipv6", Type: "host"},
			},
			want: "",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := pickPublicIP(tc.candidates); got != tc.want {
				t.Fatalf("pickPublicIP = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestSignalValidPairingCodeAutoAccepts(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "1001",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "aBc123",
		FromName:        "Alice-PC",
		FromPlatform:    "Windows",
		FromPublicIP:    "198.51.100.8",
	}, "", nil, Policy{
		AutoAccept:              true,
		AllowControl:            true,
		FPS:                     60,
		BitrateKbps:             8000,
		Resolution:              "1080p",
		Codec:                   "h264",
		ActivePairingCode:       "654321",
		ActiveCustomPairingCode: "aBc123",
		UIOnline:                true,
	})

	if got := sig.list(); len(got) != 0 {
		t.Fatalf("expected no reject signal, got %+v", got)
	}
	hostIncoming := sink.findEvents(ipc.Host, "session.incoming")
	if len(hostIncoming) != 1 {
		t.Fatalf("expected 1 host session.incoming, got %d", len(hostIncoming))
	}
	data := hostIncoming[0].data.(map[string]any)
	if data["auto_accept"] != true {
		t.Fatalf("auto_accept = %v, want true", data["auto_accept"])
	}
	if data["requires_approval"] != false {
		t.Fatalf("requires_approval = %v, want false", data["requires_approval"])
	}
	if data["has_pairing_code"] != true {
		t.Fatalf("has_pairing_code = %v, want true", data["has_pairing_code"])
	}
	if data["from_name"] != "Alice-PC" || data["from_platform"] != "Windows" || data["from_public_ip"] != "198.51.100.8" {
		t.Fatalf("caller metadata mismatch: %+v", data)
	}
	if uiIncoming := sink.findEvents(ipc.UI, "session.incoming"); len(uiIncoming) != 0 {
		t.Fatalf("expected no UI session.incoming when auto_accept=true, got %d", len(uiIncoming))
	}
}

// A correct one-time pairing code is the authorisation. Withholding the local
// approval popup must not depend on auto_accept: the user already read a code
// off the host screen and typed it into the controller.
func TestSignalValidPairingCodeSkipsApprovalEvenWhenAutoAcceptIsOff(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "1002",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "aBc123",
		FromName:        "Pixel",
		FromPlatform:    "Android",
		FromPublicIP:    "198.51.100.9",
	}, "", nil, Policy{
		AutoAccept:              false,
		AllowControl:            true,
		FPS:                     60,
		BitrateKbps:             8000,
		Resolution:              "1080p",
		Codec:                   "h264",
		ActivePairingCode:       "654321",
		ActiveCustomPairingCode: "aBc123",
		UIOnline:                true,
	})

	if got := sig.list(); len(got) != 0 {
		t.Fatalf("expected no reject signal, got %+v", got)
	}
	hostIncoming := sink.findEvents(ipc.Host, "session.incoming")
	if len(hostIncoming) != 1 {
		t.Fatalf("expected 1 host session.incoming, got %d", len(hostIncoming))
	}
	data := hostIncoming[0].data.(map[string]any)
	if data["auto_accept"] != true {
		t.Fatalf("auto_accept = %v, want true for a valid pairing code", data["auto_accept"])
	}
	if data["requires_approval"] != false {
		t.Fatalf("requires_approval = %v, want false for a valid pairing code", data["requires_approval"])
	}
	if uiIncoming := sink.findEvents(ipc.UI, "session.incoming"); len(uiIncoming) != 0 {
		t.Fatalf("expected no approval popup for a valid pairing code, got %d", len(uiIncoming))
	}
}

func TestSignalWrongPairingCodeRejectedImmediately(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "1002",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "abc123",
		FromName:        "Mallory",
		FromPlatform:    "Linux",
		FromPublicIP:    "203.0.113.99",
	}, "", nil, Policy{
		AutoAccept:              true,
		AllowControl:            true,
		ActivePairingCode:       "123456",
		ActiveCustomPairingCode: "aBc123",
		UIOnline:                true,
	})

	sent := sig.list()
	if len(sent) != 1 {
		t.Fatalf("expected 1 reject signal, got %d", len(sent))
	}
	if sent[0].to != callerID.ID || sent[0].payload.Kind != "reject" || sent[0].payload.SessionID != "1002" || sent[0].payload.Reason != "配对码无效或已过期" {
		t.Fatalf("unexpected reject signal: %+v", sent[0])
	}
	if incoming := sink.findEvents("", "session.incoming"); len(incoming) != 0 {
		t.Fatalf("expected no session.incoming events, got %+v", incoming)
	}
}

func TestSignalEmptyPairingCodeOfflineUIRejected(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "1003",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "",
		FromName:        "Bob-Laptop",
		FromPlatform:    "macOS",
		FromPublicIP:    "198.51.100.22",
	}, "", nil, Policy{
		AutoAccept:        true, // Must NEVER auto-accept without a pairing code
		AllowControl:      true,
		ActivePairingCode: "123456",
		UIOnline:          false,
	})

	sent := sig.list()
	if len(sent) != 1 {
		t.Fatalf("expected 1 reject signal, got %d", len(sent))
	}
	if sent[0].payload.Kind != "reject" || sent[0].payload.Reason != "需要被控端确认，但对方未开启桌面端界面" {
		t.Fatalf("unexpected reject signal: %+v", sent[0])
	}
	if incoming := sink.findEvents("", "session.incoming"); len(incoming) != 0 {
		t.Fatalf("expected no session.incoming events, got %+v", incoming)
	}
}

func TestSignalUnavailableHostDoesNotPromptForApproval(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	m := New(t.Context(), punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind: "offer", SessionID: "1017", CertFingerprint: device.CertFingerprint(callerID.Public),
	}, "", nil, Policy{UIOnline: true, HostUnavailable: true})
	if sent := sig.list(); len(sent) != 1 || sent[0].payload.Kind != "reject" || sent[0].payload.Reason != "对方的被控端未运行，无法接收远程协助" {
		t.Fatalf("expected host-unavailable rejection, got %+v", sent)
	}
	if incoming := sink.findEvents("", "session.incoming"); len(incoming) != 0 {
		t.Fatalf("offer reached the host or UI: %+v", incoming)
	}
}

func TestSignalEmptyPairingCodeRequiresApprovalBothHostAndUI(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "1004",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "",
		FromName:        "Bob-Laptop",
		FromPlatform:    "macOS",
		FromPublicIP:    "198.51.100.22",
	}, "", nil, Policy{
		AutoAccept:        true, // Must still force requires_approval=true, auto_accept=false!
		AllowControl:      true,
		FPS:               60,
		BitrateKbps:       8000,
		Resolution:        "auto",
		Codec:             "h264",
		ActivePairingCode: "123456",
		UIOnline:          true,
	})

	if got := sig.list(); len(got) != 0 {
		t.Fatalf("expected no reject signal, got %+v", got)
	}

	hostIncoming := sink.findEvents(ipc.Host, "session.incoming")
	if len(hostIncoming) != 1 {
		t.Fatalf("expected 1 host session.incoming, got %d", len(hostIncoming))
	}
	hd := hostIncoming[0].data.(map[string]any)
	if hd["auto_accept"] != false {
		t.Fatalf("host auto_accept = %v, want false", hd["auto_accept"])
	}
	if hd["requires_approval"] != true {
		t.Fatalf("host requires_approval = %v, want true", hd["requires_approval"])
	}
	if hd["has_pairing_code"] != false {
		t.Fatalf("host has_pairing_code = %v, want false", hd["has_pairing_code"])
	}
	if hd["from_name"] != "Bob-Laptop" || hd["from_platform"] != "macOS" || hd["from_public_ip"] != "198.51.100.22" {
		t.Fatalf("host caller metadata mismatch: %+v", hd)
	}

	uiIncoming := sink.findEvents(ipc.UI, "session.incoming")
	if len(uiIncoming) != 1 {
		t.Fatalf("expected 1 ui session.incoming, got %d", len(uiIncoming))
	}
	ud := uiIncoming[0].data.(map[string]any)
	if ud["session_id"] != "1004" || ud["from_device_id"] != callerID.ID {
		t.Fatalf("ui ids mismatch: %+v", ud)
	}
	if ud["from_name"] != "Bob-Laptop" || ud["from_platform"] != "macOS" || ud["from_public_ip"] != "198.51.100.22" {
		t.Fatalf("ui caller metadata mismatch: %+v", ud)
	}
	if ud["requires_approval"] != true || ud["allow_control"] != true {
		t.Fatalf("ui flags mismatch: %+v", ud)
	}

	// Rejecting before approval should notify both Host and UI of failed state so UI closes ApprovalPopup.
	if err := m.Reject("1004", "对方拒绝了连接请求"); err != nil {
		t.Fatalf("Reject failed: %v", err)
	}
	hostStates := sink.findEvents(ipc.Host, "session.state")
	uiStates := sink.findEvents(ipc.UI, "session.state")
	if len(hostStates) == 0 || hostStates[len(hostStates)-1].data.(stateEvent).State != Failed {
		t.Fatalf("expected host session.state=failed, got %+v", hostStates)
	}
	if len(uiStates) == 0 || uiStates[len(uiStates)-1].data.(stateEvent).State != Failed {
		t.Fatalf("expected ui session.state=failed, got %+v", uiStates)
	}
}

func TestStartIncludesPairingCodeAndCallerMetadataInOffer(t *testing.T) {
	callerID, hostID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	sockets, err := punch.Open(0)
	if err != nil {
		t.Fatal(err)
	}
	defer sockets.Close()
	transport, err := quicx.New(ctx, sockets, callerID)
	if err != nil {
		t.Fatal(err)
	}
	defer transport.Close()

	m := New(ctx, sockets, transport, callerID, sink, newDiscardLogger(), "")
	defer m.Close()

	sid, err := m.Start(sig, hostID.ID, "", "", "control", "789012", "Workstation", "Windows", nil)
	if err != nil {
		t.Fatal(err)
	}

	select {
	case rec := <-sig.ch:
		if rec.to != hostID.ID {
			t.Fatalf("offer to = %q, want %q", rec.to, hostID.ID)
		}
		if rec.payload.Kind != "offer" || rec.payload.SessionID != sid {
			t.Fatalf("unexpected offer payload: %+v", rec.payload)
		}
		if rec.payload.PairingCode != "789012" {
			t.Fatalf("PairingCode = %q, want 789012", rec.payload.PairingCode)
		}
		if rec.payload.FromName != "Workstation" || rec.payload.FromPlatform != "Windows" {
			t.Fatalf("caller metadata = (%q, %q), want (Workstation, Windows)", rec.payload.FromName, rec.payload.FromPlatform)
		}
		wantIP := pickPublicIP(rec.payload.Candidates)
		if rec.payload.FromPublicIP != wantIP {
			t.Fatalf("FromPublicIP = %q, want %q", rec.payload.FromPublicIP, wantIP)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for offer signal")
	}
}

func TestControllerCancelClosesRemoteApprovalPopup(t *testing.T) {
	callerID, hostID := newTestIdentities(t)
	callerSink := &fakeSink{}
	hostSink := &fakeSink{}
	callerSig := newFakeSignaler()
	hostSig := newFakeSignaler()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	sockets, err := punch.Open(0)
	if err != nil {
		t.Fatal(err)
	}
	defer sockets.Close()
	transport, err := quicx.New(ctx, sockets, callerID)
	if err != nil {
		t.Fatal(err)
	}
	defer transport.Close()

	callerMgr := New(ctx, sockets, transport, callerID, callerSink, newDiscardLogger(), "")
	defer callerMgr.Close()
	hostMgr := New(ctx, punch.Sockets{}, nil, hostID, hostSink, newDiscardLogger(), "")
	defer hostMgr.Close()

	// Controller starts connecting without a pairing code.
	sid, err := callerMgr.Start(callerSig, hostID.ID, "", "", "control", "", "Caller-PC", "Windows", nil)
	if err != nil {
		t.Fatal(err)
	}

	var offer recordedSignal
	select {
	case offer = <-callerSig.ch:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for offer")
	}

	// Host receives the offer -> notifies both Host and UI (ApprovalPopup).
	hostMgr.Signal(hostSig, callerID.ID, offer.payload, "", nil, Policy{
		AutoAccept:   true,
		AllowControl: true,
		UIOnline:     true,
	})
	if len(hostSink.findEvents(ipc.UI, "session.incoming")) != 1 {
		t.Fatal("expected host UI to receive session.incoming")
	}

	// Controller cancels while host is awaiting user approval.
	if err := callerMgr.CloseSession(ipc.UI, sid); err != nil {
		t.Fatalf("CloseSession failed: %v", err)
	}

	var cancelSig recordedSignal
	select {
	case cancelSig = <-callerSig.ch:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for cancel reject signal")
	}
	if cancelSig.to != hostID.ID || cancelSig.payload.Kind != "reject" || cancelSig.payload.SessionID != sid || cancelSig.payload.Reason != "controller cancelled" {
		t.Fatalf("unexpected cancel signal: %+v", cancelSig)
	}

	// Deliver cancel reject signal to host -> must finish session and notify both Host and UI.
	hostMgr.Signal(hostSig, callerID.ID, cancelSig.payload, "", nil, Policy{UIOnline: true})

	hostStates := hostSink.findEvents(ipc.Host, "session.state")
	if len(hostStates) == 0 || hostStates[len(hostStates)-1].data.(stateEvent).State != Failed {
		t.Fatalf("expected host session.state=failed, got %+v", hostStates)
	}
	uiStates := hostSink.findEvents(ipc.UI, "session.state")
	if len(uiStates) == 0 || uiStates[len(uiStates)-1].data.(stateEvent).State != Failed {
		t.Fatalf("expected host UI session.state=failed to close ApprovalPopup, got %+v", uiStates)
	}
	if err := hostMgr.Accept(sid, quicx.Permission{View: true, Control: true}); err == nil {
		t.Fatal("expected host Accept to fail after controller cancelled")
	}
}

// A host session that auto_accept waved through never raises an approval
// popup, so uiNotified stays false. The local UI still has to learn that the
// machine came under control and when that ended, otherwise the controlled
// side shows no banner at all.
func TestHostSessionStateReachesUIWithoutApprovalPopup(t *testing.T) {
	hostID, _ := newTestIdentities(t)
	sink := &fakeSink{}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")

	e := &entry{id: "auto-accepted", role: ipc.Host, state: Connecting, uiNotified: false}
	m.mu.Lock()
	m.sessions[e.id] = e
	m.move(e, Authorizing, nil)
	m.move(e, Connected, nil)
	delete(m.sessions, e.id)
	m.mu.Unlock()

	states := sink.findEvents(ipc.UI, "session.state")
	if len(states) != 1 {
		t.Fatalf("expected exactly one UI session.state, got %d: %+v", len(states), states)
	}
	if got := states[0].data.(stateEvent).State; got != Connected {
		t.Fatalf("UI state = %s, want connected", got)
	}
}

// TestIncomingOfferEventMetadataTruncated pins the G-N1 outbound guard: an
// offer whose peer-controlled strings would overflow the 64 KiB IPC control
// frame must be truncated (UTF-8 safely) instead of reaching ipc.WriteFrame.
func TestIncomingOfferEventMetadataTruncated(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	m := New(t.Context(), punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "1031",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		FromName:        strings.Repeat("<", 11000), // escapes 6x in JSON
		FromPlatform:    strings.Repeat("平", 500),   // multi-byte runes
		FromPublicIP:    strings.Repeat("1", 400),
	}, "", nil, Policy{UIOnline: true})

	incoming := sink.findEvents(ipc.UI, "session.incoming")
	if len(incoming) != 1 {
		t.Fatalf("session.incoming events = %d, want 1", len(incoming))
	}
	data := incoming[0].data.(map[string]any)
	for _, field := range []string{"from_name", "from_platform", "from_public_ip"} {
		value, _ := data[field].(string)
		if len(value) > maxEventName || !utf8.ValidString(value) {
			t.Fatalf("%s = %d bytes (valid UTF-8=%v), want <= %d valid bytes",
				field, len(value), utf8.ValidString(value), maxEventName)
		}
	}
	if name := data["from_name"].(string); name != strings.Repeat("<", maxEventName) {
		t.Fatalf("from_name truncated to %d bytes, want exactly %d", len(name), maxEventName)
	}
	if platform := data["from_platform"].(string); len(platform) != maxEventName-maxEventName%3 {
		t.Fatalf("from_platform = %d bytes, want a whole 3-byte rune boundary (%d)", len(platform), maxEventName-maxEventName%3)
	}
}

// TestPeerRejectReasonTruncated pins the same guard for the reason string that
// is embedded in the session.state error delivered to the UI.
func TestPeerRejectReasonTruncated(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	m := New(t.Context(), punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	// Register the outgoing UI session directly so no negotiation worker races
	// the injected reject.
	e := &entry{id: "1032", number: 1032, role: ipc.UI, peer: callerID.ID, signaler: sig}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	m.Signal(sig, callerID.ID, signal.Payload{Kind: "reject", SessionID: e.id, Reason: strings.Repeat("r", 4000)}, "", nil, Policy{})

	failed := sink.findEvents(ipc.UI, "session.state")
	if len(failed) == 0 {
		t.Fatal("no session.state event after peer reject")
	}
	ev := failed[len(failed)-1].data.(stateEvent)
	if ev.State != Failed || ev.Error == nil {
		t.Fatalf("last state = %+v, want failed with error", ev)
	}
	if len(ev.Error.Message) > maxEventReason || !utf8.ValidString(ev.Error.Message) {
		t.Fatalf("error message = %d bytes, want <= %d valid bytes", len(ev.Error.Message), maxEventReason)
	}
}
