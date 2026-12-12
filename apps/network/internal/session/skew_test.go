package session

import (
	"context"
	"testing"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

// plainSignaler carries signaling payloads unchanged and can hold the answer back
// to emulate a congested signaling channel.
type plainSignaler struct {
	selfID      string
	deliver     func(from string, p signal.Payload)
	answerDelay time.Duration
}

func (s *plainSignaler) Send(_ context.Context, _ string, p signal.Payload) error {
	delay := time.Duration(0)
	if p.Kind == "answer" {
		delay = s.answerDelay
	}
	go func() {
		if delay > 0 {
			time.Sleep(delay)
		}
		s.deliver(s.selfID, p)
	}()
	return nil
}

// TestDirectConnectionSurvivesSlowSignaling reproduces the field report where both
// peers held routable addresses, yet the session failed with PROBE_TIMEOUT: the
// answer took almost ten seconds to arrive, so the host had already finished its
// probe round before the caller started its own. The host must keep the expectation
// open (instead of 1.5s / 12s) and the caller must pick up the probes that arrived
// before its window opened. Both ends have to end up on the direct path — a relay
// fallback would hide the defect this test exists for.
func TestDirectConnectionSurvivesSlowSignaling(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()

	clientID, hostID := newTestIdentities(t)
	newNode := func(id *device.Identity) (*Manager, *fakeSink) {
		sock, err := punch.Listen("ipv4", 0)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(sock.Close)
		sockets := punch.Sockets{IPv4: sock}
		tr, err := quicx.New(ctx, sockets, id)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(tr.Close)
		sink := &fakeSink{}
		m := New(ctx, sockets, tr, id, sink, newDiscardLogger(), "")
		t.Cleanup(m.Close)
		return m, sink
	}

	clientMgr, clientSink := newNode(clientID)
	hostMgr, hostSink := newNode(hostID)

	// Six seconds is well past the four second probe window: the host probes first
	// and gives up before the caller has even learned the candidates. The answer is
	// what gets held back, and that travels through the host's signaler.
	clientSig := &plainSignaler{selfID: clientID.ID}
	hostSig := &plainSignaler{selfID: hostID.ID, answerDelay: 6 * time.Second}

	hostPolicy := Policy{
		AutoAccept:        true,
		AllowControl:      true,
		FPS:               60,
		BitrateKbps:       8000,
		Resolution:        "auto",
		Codec:             "h264",
		ActivePairingCode: "123456",
		UIOnline:          true,
	}
	clientSig.deliver = func(from string, p signal.Payload) {
		hostMgr.Signal(hostSig, from, p, "", nil, hostPolicy)
		if p.Kind == "offer" {
			_ = hostMgr.Accept(p.SessionID, quicx.Permission{View: true, Control: true})
		}
	}
	hostSig.deliver = func(from string, p signal.Payload) {
		clientMgr.Signal(clientSig, from, p, "", nil, Policy{})
	}

	sid, err := clientMgr.Start(clientSig, hostID.ID, "", "", "control", "123456", "Client", "Windows", nil, StartOption{})
	if err != nil {
		t.Fatal(err)
	}

	waitConnected := func(name string, s *fakeSink, role string) stateEvent {
		deadline := time.Now().Add(30 * time.Second)
		for time.Now().Before(deadline) {
			for _, ev := range s.findEvents(role, "session.state") {
				se := ev.data.(stateEvent)
				if se.SessionID != sid {
					continue
				}
				if se.State == Connected {
					return se
				}
				if se.State == Failed {
					t.Fatalf("%s failed: %+v", name, se.Error)
				}
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatalf("%s never reached connected", name)
		return stateEvent{}
	}

	if se := waitConnected("client", clientSink, ipc.UI); se.Transport != "quic" {
		t.Fatalf("client transport = %q, want quic (direct)", se.Transport)
	}
	if se := waitConnected("host", hostSink, ipc.Host); se.Transport != "quic" {
		t.Fatalf("host transport = %q, want quic (direct)", se.Transport)
	}
}
