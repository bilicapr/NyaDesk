package session

import (
	"testing"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/signal"
)

// F-04: a valid pairing code means the peer already proved knowledge of the
// host's secret, so the offer is auto-accepted with requires_approval=false
// even when the host normally requires desktop approval.
func TestSignalValidPairingCodeSkipsDesktopAuthApproval(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	m := New(t.Context(), punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "1040",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "aBc123",
		FromName:        "Bob-Laptop",
	}, "", nil, Policy{
		AutoAccept:              false,
		AllowControl:            true,
		ActiveCustomPairingCode: "aBc123",
		UIOnline:                false,
		RequireDesktopAuth:      true,
	})

	if got := sig.list(); len(got) != 0 {
		t.Fatalf("valid pairing code must not be rejected, got %+v", got)
	}
	incoming := sink.findEvents(ipc.Host, "session.incoming")
	if len(incoming) != 1 {
		t.Fatalf("host session.incoming = %d, want 1", len(incoming))
	}
	hd := incoming[0].data.(map[string]any)
	if hd["auto_accept"] != true || hd["requires_approval"] != false || hd["has_pairing_code"] != true {
		t.Fatalf("pairing-code offer flags = %+v, want auto_accept=true requires_approval=false has_pairing_code=true", hd)
	}
}

func TestSignalDesktopAuthWithoutPairingCodeStillRequiresApproval(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	m := New(t.Context(), punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "1041",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "",
	}, "", nil, Policy{
		AutoAccept:              true,
		AllowControl:            true,
		ActiveCustomPairingCode: "aBc123",
		UIOnline:                true,
		RequireDesktopAuth:      true,
	})

	if got := sig.list(); len(got) != 0 {
		t.Fatalf("code-less offer should prompt, got reject %+v", got)
	}
	incoming := sink.findEvents(ipc.Host, "session.incoming")
	if len(incoming) != 1 {
		t.Fatalf("host session.incoming = %d, want 1", len(incoming))
	}
	hd := incoming[0].data.(map[string]any)
	if hd["auto_accept"] != false || hd["requires_approval"] != true {
		t.Fatalf("code-less desktop-auth offer flags = %+v, want auto_accept=false requires_approval=true", hd)
	}
}

// F-11: allow_connections=false rejects new inbound offers before any local
// session or approval prompt is created, even with a valid pairing code.
func TestSignalDisallowIncomingRejectsOffer(t *testing.T) {
	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	sig := newFakeSignaler()
	m := New(t.Context(), punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	m.Signal(sig, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "1042",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "123456",
	}, "", nil, Policy{
		AutoAccept:        true,
		AllowControl:      true,
		ActivePairingCode: "123456",
		UIOnline:          true,
		DisallowIncoming:  true,
	})

	sent := sig.list()
	if len(sent) != 1 || sent[0].payload.Kind != "reject" || sent[0].payload.Reason != "对方已关闭允许远程协助" {
		t.Fatalf("expected allow_connections rejection, got %+v", sent)
	}
	if events := sink.findEvents("", "session.incoming"); len(events) != 0 {
		t.Fatalf("disabled inbound connection still created session events: %+v", events)
	}
	if events := sink.findEvents("", "session.state"); len(events) != 0 {
		t.Fatalf("disabled inbound connection still created session state: %+v", events)
	}
}
