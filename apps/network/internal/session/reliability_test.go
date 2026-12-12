package session

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/relay"
	"nyadesk/net/internal/signal"
)

func TestMouseMoveBurstCoalescedNeverKillsSession(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	newPeer := func() (*quicx.Transport, *device.Identity, netip.AddrPort) {
		// This test dials over loopback, which is no longer advertised to real
		// peers by default.
		t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
		id, err := device.Load(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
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
		for _, c := range sockets.Gather(ctx, nil) {
			a, err := punch.CandidateAddr(c)
			if err == nil && a.Addr().IsLoopback() {
				return tr, id, a
			}
		}
		t.Fatal("missing loopback")
		return nil, nil, netip.AddrPort{}
	}
	clientTr, clientID, _ := newPeer()
	hostTr, hostID, addr := newPeer()
	peer := func(id *device.Identity) quicx.PeerIdentity {
		return quicx.PeerIdentity{ID: id.ID, DeviceFingerprint: id.Fingerprint, CertFingerprint: device.CertFingerprint(id.Public)}
	}
	pending, stop := hostTr.Expect("555", peer(clientID))
	defer stop()
	conn, err := clientTr.Dial(ctx, addr, "555", peer(hostID))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseWithError(0, "done")
	go func() {
		h, err := pending.Accept(ctx)
		if err == nil {
			_, _ = quicx.AuthorizeHost(ctx, h, quicx.Permission{View: true, Control: true}, "", "")
		}
	}()
	cs, err := quicx.AuthorizeClient(ctx, conn, "555", "", false)
	if err != nil {
		t.Fatal(err)
	}

	sink := &fakeSink{}
	m := New(ctx, punch.Sockets{}, nil, clientID, sink, newDiscardLogger(), "")
	defer m.Close()

	e := &entry{id: "555", number: 555, role: ipc.UI, peer: hostID.ID}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected
	e.link = cs

	// Blast 1000 mouse_move events while no writer goroutine is draining -> must coalesce, never kill!
	for i := 0; i < 1000; i++ {
		raw, _ := json.Marshal(inputFrame{
			SessionID: "555",
			Event:     json.RawMessage(fmt.Sprintf(`{"kind":"mouse_move","screen":0,"x":%.4f,"y":0.5}`, float64(i)/1000.0)),
		})
		m.Frame(ipc.UI, ipc.Input, raw)
	}
	// Interleave a critical key event
	keyRaw, _ := json.Marshal(inputFrame{
		SessionID: "555",
		Event:     json.RawMessage(`{"kind":"key","code":4,"down":true}`),
	})
	m.Frame(ipc.UI, ipc.Input, keyRaw)

	m.mu.Lock()
	st := e.state
	qLen := len(e.input)
	m.mu.Unlock()
	if st != Connected {
		t.Fatalf("session state = %s, want connected (mouse_move burst must never kill session)", st)
	}
	if qLen != 1 {
		t.Fatalf("critical input queue len = %d, want 1", qLen)
	}
	e.mouseMu.Lock()
	latest := e.latestMouse
	e.mouseMu.Unlock()
	if latest == nil || latest.ev.X == nil || *latest.ev.X < 0.99 {
		t.Fatalf("expected coalesced latest mouse x ~0.999, got %+v", latest)
	}
}

func TestHostVideoCongestionDropsNonKeyframeAndRequestsIDR(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	hostID, callerID := newTestIdentities(t)
	sink := &fakeSink{}
	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	e := &entry{id: "701", number: 701, role: ipc.Host, peer: callerID.ID}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected

	makeFrame := func(seq uint64, flags byte) []byte {
		b := make([]byte, ipc.VideoHeader+16)
		binary.LittleEndian.PutUint64(b[0:8], 701)
		binary.LittleEndian.PutUint64(b[8:16], seq)
		b[16] = flags
		return b
	}

	// Fill e.video (cap 4)
	for i := uint64(0); i < 4; i++ {
		m.Frame(ipc.Host, ipc.Video, makeFrame(i, 0))
	}
	// 5th P-frame overflows -> must NOT block, must drop, set hostAwaitIDR, emit force_idr + net_feedback!
	m.Frame(ipc.Host, ipc.Video, makeFrame(4, 0))
	m.Frame(ipc.Host, ipc.Video, makeFrame(5, 0))

	if !e.hostAwaitIDR.Load() {
		t.Fatal("expected hostAwaitIDR=true after dropping P-frame on full queue")
	}
	if e.hostDropped.Load() < 2 {
		t.Fatalf("hostDropped = %d, want >= 2", e.hostDropped.Load())
	}
	ctrls := sink.findEvents(ipc.Host, "session.control")
	if len(ctrls) == 0 {
		t.Fatal("expected force_idr session.control event to Host")
	}
	fbs := sink.findEvents(ipc.Host, "session.net_feedback")
	if len(fbs) == 0 {
		t.Fatal("expected immediate session.net_feedback event to Host")
	}
	if fb, ok := fbs[0].data.(netFeedbackEvent); !ok || !fb.Congested || fb.SessionID != "701" {
		t.Fatalf("unexpected net_feedback event: %+v", fbs[0].data)
	}

	// Fresh IDR keyframe clears hostAwaitIDR and evicts stale frames to enqueue cleanly!
	m.Frame(ipc.Host, ipc.Video, makeFrame(6, ipc.FlagKeyframe|ipc.FlagConfig))
	if e.hostAwaitIDR.Load() {
		t.Fatal("expected hostAwaitIDR=false after fresh IDR arrived")
	}
	if len(e.video) != 1 {
		t.Fatalf("expected stale frames evicted and fresh IDR queued (len=1), got len=%d", len(e.video))
	}
	got := <-e.video
	if binary.LittleEndian.Uint64(got[8:16]) != 6 {
		t.Fatalf("queued frame seq = %d, want 6 (fresh IDR)", binary.LittleEndian.Uint64(got[8:16]))
	}
}

// relayTestBridge wires two Managers directly in-memory for signaling while serving
// a real HTTP/WebSocket /v1/relay server, simulating 100% blocked direct UDP (Symmetric NAT).
type relayTestSignaler struct {
	mu       sync.Mutex
	relayURL string
	token    string
	deliver  func(from string, p signal.Payload)
	selfID   string
}

func (r *relayTestSignaler) Send(_ context.Context, _ string, p signal.Payload) error {
	// Strip all candidates on offer/answer to simulate 100% blocked direct UDP (Symmetric NAT).
	if p.Kind == "offer" || p.Kind == "answer" {
		// Provide an unreachable TEST-NET-1 candidate so Probe times out instead of returning ErrEmpty.
		p.Candidates = []signal.Candidate{{Addr: "192.0.2.1:9", Family: "ipv4", Type: "srflx"}}
	}
	go r.deliver(r.selfID, p)
	return nil
}

func (r *relayTestSignaler) DialRelay(ctx context.Context, relayBaseURL, sessionID, role, peerID string) (*relay.PacketConn, net.Addr, error) {
	base := relayBaseURL
	if base == "" {
		base = r.relayURL
	}
	return relay.Dial(ctx, &http.Client{}, base, r.token, sessionID, role, peerID)
}

func TestSymmetricNATRelayFallbackEndToEnd(t *testing.T) {
	// Local test /v1/relay WebSocket room server
	var roomMu sync.Mutex
	rooms := make(map[string]map[string]*websocket.Conn)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/relay" {
			http.NotFound(w, r)
			return
		}
		sid := r.URL.Query().Get("session_id")
		role := r.URL.Query().Get("role")
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		conn.SetReadLimit(4096)
		roomMu.Lock()
		if rooms[sid] == nil {
			rooms[sid] = make(map[string]*websocket.Conn)
		}
		rooms[sid][role] = conn
		roomMu.Unlock()
		defer func() {
			roomMu.Lock()
			if rm := rooms[sid]; rm != nil && rm[role] == conn {
				delete(rm, role)
			}
			roomMu.Unlock()
		}()
		peerRole := "host"
		if role == "host" {
			peerRole = "client"
		}
		for {
			typ, data, err := conn.Read(r.Context())
			if err != nil {
				return
			}
			if typ != websocket.MessageBinary {
				continue
			}
			roomMu.Lock()
			dst := rooms[sid][peerRole]
			roomMu.Unlock()
			if dst != nil {
				wctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
				_ = dst.Write(wctx, websocket.MessageBinary, data)
				cancel()
			}
		}
	}))
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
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

	clientSig := &relayTestSignaler{relayURL: srv.URL, token: "tok-c", selfID: clientID.ID}
	hostSig := &relayTestSignaler{relayURL: srv.URL, token: "tok-h", selfID: hostID.ID}

	hostPolicy := Policy{
		AutoAccept:        true,
		AllowControl:      true,
		FPS:               60,
		BitrateKbps:       8000,
		Resolution:        "auto",
		Codec:             "h264",
		ActivePairingCode: "123456",
		UIOnline:          true,
		RelayEnabled:      true,
		RelayURL:          srv.URL,
	}
	clientSig.deliver = func(from string, p signal.Payload) {
		hostMgr.Signal(hostSig, from, p, "", nil, hostPolicy)
		if p.Kind == "offer" {
			// Host auto-accepts once offer arrives
			_ = hostMgr.Accept(p.SessionID, quicx.Permission{View: true, Control: true})
		}
	}
	hostSig.deliver = func(from string, p signal.Payload) {
		clientMgr.Signal(clientSig, from, p, "", nil, Policy{RelayEnabled: true, RelayURL: srv.URL})
	}

	sid, err := clientMgr.Start(clientSig, hostID.ID, "", "", "control", "123456", "Client", "Windows", nil, StartOption{
		RelayEnabled: true,
		RelayURL:     srv.URL,
	})
	if err != nil {
		t.Fatal(err)
	}

	waitConnected := func(name string, s *fakeSink, role string) stateEvent {
		deadline := time.Now().Add(15 * time.Second)
		for time.Now().Before(deadline) {
			for _, ev := range s.findEvents(role, "session.state") {
				se := ev.data.(stateEvent)
				if se.SessionID == sid && se.State == Connected {
					return se
				}
				if se.SessionID == sid && se.State == Failed {
					t.Fatalf("%s failed: %+v", name, se.Error)
				}
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatalf("%s timed out waiting for relay connected state", name)
		return stateEvent{}
	}

	cse := waitConnected("client", clientSink, ipc.UI)
	hse := waitConnected("host", hostSink, ipc.Host)
	if cse.Transport != "relay" || hse.Transport != "relay" {
		t.Fatalf("expected transport=relay on both ends, got client=%q host=%q", cse.Transport, hse.Transport)
	}
}
