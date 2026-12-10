package session

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"sync"
	"testing"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

type localSignal struct{ deliver func(signal.Payload) }

func (s *localSignal) Send(_ context.Context, _ string, payload signal.Payload) error {
	s.deliver(payload)
	return nil
}

type routedSink struct {
	fakeSink
	mu     sync.Mutex
	frames map[byte][][]byte
}

func (s *routedSink) Broadcast(_ string, kind byte, data []byte) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.frames[kind] = append(s.frames[kind], append([]byte(nil), data...))
}

func (s *routedSink) received(kind byte, predicate func([]byte) bool) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, frame := range s.frames[kind] {
		if predicate(frame) {
			return true
		}
	}
	return false
}

// Use real local QUIC sessions and independent sinks. Replacing the controller's
// network must not close the original link, cross its media, or retarget input.
func TestConcurrentRemoteSessionsAcrossNetworkChange(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	log := newDiscardLogger()

	open := func(id *device.Identity) (punch.Sockets, *quicx.Transport) {
		t.Helper()
		sock, err := punch.Listen("ipv4", 0, log)
		if err != nil {
			t.Fatal(err)
		}
		sockets := punch.Sockets{IPv4: sock}
		tr, err := quicx.New(ctx, sockets, id, log)
		if err != nil {
			sockets.Close()
			t.Fatal(err)
		}
		return sockets, tr
	}
	newNode := func() (*Manager, *routedSink) {
		t.Helper()
		id, err := device.Load(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		sockets, tr := open(id)
		sink := &routedSink{frames: make(map[byte][][]byte)}
		node := NewOwned(ctx, sockets, tr, id, sink, log, "")
		t.Cleanup(node.Close)
		return node, sink
	}
	wait := func(description string, done func() bool) {
		t.Helper()
		for !done() {
			select {
			case <-ctx.Done():
				t.Fatalf("timed out: %s", description)
			case <-time.After(5 * time.Millisecond):
			}
		}
	}
	controller, controllerSink := newNode()
	hostA, sinkA := newNode()
	hostB, sinkB := newNode()
	connect := func(host *Manager, sink *routedSink, request string, wantPermissions int) string {
		t.Helper()
		policy := Policy{AutoAccept: true, AllowControl: true, ActivePairingCode: "123456"}
		toHost := &localSignal{}
		back := &localSignal{deliver: func(p signal.Payload) {
			controller.Signal(toHost, host.id.ID, p, "", nil, Policy{})
		}}
		toHost.deliver = func(p signal.Payload) {
			host.Signal(back, controller.id.ID, p, "", nil, policy)
			if p.Kind == "offer" {
				_ = host.Accept(p.SessionID, quicx.Permission{View: true, Control: true})
			}
		}
		sid, err := controller.Start(toHost, host.id.ID, "", "", "control", "123456", "Test", "Windows", nil,
			StartOption{RequestID: request})
		if err != nil {
			t.Fatal(err)
		}
		wait("controller and host permission events", func() bool {
			for _, ev := range controllerSink.findEvents(ipc.UI, "session.state") {
				s := ev.data.(stateEvent)
				if s.SessionID == sid {
					if s.RequestID != request {
						t.Fatalf("state event request id = %q, want %q", s.RequestID, request)
					}
					if s.State == Failed {
						t.Fatalf("connection failed: %+v", s.Error)
					}
				}
			}
			return len(sink.findEvents(ipc.Host, "session.permission")) == 1 &&
				len(controllerSink.findEvents(ipc.UI, "session.permission")) == wantPermissions
		})
		return sid
	}

	a := connect(hostA, sinkA, "first", 1)
	controller.mu.Lock()
	oldPath := controller.sessions[a].network
	controller.mu.Unlock()
	sockets, tr := open(controller.id)
	if !controller.ReplaceNetwork(sockets, tr) {
		tr.Close()
		sockets.Close()
		t.Fatal("network replacement failed")
	}
	b := connect(hostB, sinkB, "second", 2)
	controller.mu.Lock()
	correct := controller.sessions[a].network == oldPath && controller.sessions[b].network == controller.network && controller.network != oldPath
	controller.mu.Unlock()
	if !correct {
		t.Fatal("network paths not scoped to session creation")
	}

	video := func(host *Manager, sid string, sequence uint64, screen byte) {
		id, _ := parseID(sid)
		frame := make([]byte, ipc.VideoHeader+5)
		binary.LittleEndian.PutUint64(frame, id)
		binary.LittleEndian.PutUint64(frame[8:], sequence)
		frame[16] = 1 // keyframe
		frame[17] = screen
		copy(frame[ipc.VideoHeader:], []byte{0, 0, 0, 1, 0x65})
		host.Frame(ipc.Host, ipc.Video, frame)
	}
	expectVideo := func(sid string, sequence uint64, screen byte) {
		id, _ := parseID(sid)
		wait("video for session "+sid, func() bool {
			return controllerSink.received(ipc.Video, func(frame []byte) bool {
				return binary.LittleEndian.Uint64(frame) == id &&
					binary.LittleEndian.Uint64(frame[8:]) == sequence && frame[17] == screen
			})
		})
	}
	video(hostA, a, 11, 0)
	video(hostB, b, 22, 1)
	expectVideo(a, 11, 0)
	expectVideo(b, 22, 1)

	input, err := json.Marshal(inputFrame{SessionID: b, Event: json.RawMessage(`{"kind":"key","code":4,"down":true}`)})
	if err != nil {
		t.Fatal(err)
	}
	controller.Frame(ipc.UI, ipc.Input, input)
	checkInput := func(frame []byte) bool {
		var i inputFrame
		return json.Unmarshal(frame, &i) == nil && i.SessionID == b
	}
	wait("input delivered to B", func() bool { return sinkB.received(ipc.Input, checkInput) })
	if sinkA.received(ipc.Input, checkInput) {
		t.Fatal("input for B reached A")
	}

	if err := controller.CloseSession(ipc.UI, a); err != nil {
		t.Fatal(err)
	}
	video(hostB, b, 23, 1)
	expectVideo(b, 23, 1)
}
