package signal

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"nyadesk/net/internal/device"
)

func TestReconnectDelaySchedule(t *testing.T) {
	want := []time.Duration{
		300 * time.Millisecond,
		1 * time.Second,
		2 * time.Second,
		5 * time.Second,
		5 * time.Second,
		5 * time.Second,
	}
	for attempt, d := range want {
		if got := reconnectDelay(attempt); got != d {
			t.Fatalf("reconnectDelay(%d) = %v, want %v", attempt, got, d)
		}
	}
}

// relayCredentialRecorder accepts relay WebSockets and records the Authorization
// header of every dial so tests can prove which credential (if any) was sent.
type relayCredentialRecorder struct {
	mu      sync.Mutex
	headers []string
}

func (r *relayCredentialRecorder) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	r.mu.Lock()
	r.headers = append(r.headers, req.Header.Get("Authorization"))
	r.mu.Unlock()
	conn, err := websocket.Accept(w, req, nil)
	if err != nil {
		return
	}
	defer conn.CloseNow()
	for {
		if _, _, err := conn.Read(req.Context()); err != nil {
			return
		}
	}
}

func (r *relayCredentialRecorder) seen() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.headers...)
}

func (r *relayCredentialRecorder) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.headers)
}

// TestDialRelayCredentialScope pins the trust boundary: the signaling device
// token is only reused for relays on the signaling origin, while a cross-origin
// relay needs its own configured credential and is refused otherwise.
func TestDialRelayCredentialScope(t *testing.T) {
	const (
		deviceToken = "device-token"
		relaySecret = "relay-secret"
	)
	signalRec := &relayCredentialRecorder{}
	signalSrv := httptest.NewServer(signalRec)
	defer signalSrv.Close()
	relayRec := &relayCredentialRecorder{}
	relaySrv := httptest.NewServer(relayRec)
	defer relaySrv.Close()

	identity, err := device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := identity.SaveToken(signalSrv.URL, deviceToken); err != nil {
		t.Fatal(err)
	}
	client := New(signalSrv.URL, identity)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	expectNoDeviceToken := func(where string, headers []string) {
		t.Helper()
		for _, h := range headers {
			if h == "Bearer "+deviceToken {
				t.Fatalf("%s received the signaling device token: %v", where, headers)
			}
		}
	}

	// 1. Same origin (default relay endpoint): reuse the device token.
	pc, _, err := client.DialRelay(ctx, signalSrv.URL+"/", "1", "client", "peer")
	if err != nil {
		t.Fatalf("same-origin relay dial failed: %v", err)
	}
	pc.Close()
	if got := signalRec.seen(); len(got) != 1 || got[0] != "Bearer "+deviceToken {
		t.Fatalf("same-origin relay saw %v; want the device token", got)
	}

	// 2. Unset relay URL: falls back to the signaling base, behavior unchanged.
	pc, _, err = client.DialRelay(ctx, "", "2", "client", "peer")
	if err != nil {
		t.Fatalf("default relay dial failed: %v", err)
	}
	pc.Close()
	if got := signalRec.seen(); len(got) != 2 {
		t.Fatalf("signal origin saw %d dials; want 2", len(got))
	}

	// 3. Cross origin without a configured credential: refused before any request.
	_, _, err = client.DialRelay(ctx, relaySrv.URL, "3", "client", "peer")
	if ErrorCode(err) != "RELAY_CREDENTIAL_REQUIRED" {
		t.Fatalf("cross-origin dial error = %v; want RELAY_CREDENTIAL_REQUIRED", err)
	}
	if relayRec.count() != 0 {
		t.Fatalf("cross-origin relay received a request without a credential: %v", relayRec.seen())
	}
	expectNoDeviceToken("cross-origin relay", relayRec.seen())

	// 4. Cross origin with an explicit credential: only that credential travels.
	client.SetRelayToken(relaySecret)
	pc, _, err = client.DialRelay(ctx, relaySrv.URL+"//", "4", "host", "peer")
	if err != nil {
		t.Fatalf("cross-origin dial with a configured credential failed: %v", err)
	}
	pc.Close()
	if got := relayRec.seen(); len(got) != 1 || got[0] != "Bearer "+relaySecret {
		t.Fatalf("cross-origin relay saw %v; want only the relay credential", got)
	}
	expectNoDeviceToken("cross-origin relay", relayRec.seen())
	if got := signalRec.seen(); len(got) != 2 {
		t.Fatalf("relay credential leaked to the signaling origin: %v", got)
	}

	// 5. Clearing the credential returns to refusing a cross-origin relay.
	client.SetRelayToken("")
	_, _, err = client.DialRelay(ctx, relaySrv.URL, "5", "client", "peer")
	if ErrorCode(err) != "RELAY_CREDENTIAL_REQUIRED" {
		t.Fatalf("dial after clearing the credential = %v; want RELAY_CREDENTIAL_REQUIRED", err)
	}
	if relayRec.count() != 1 {
		t.Fatalf("cleared credential still dialed: %v", relayRec.seen())
	}
}

// TestAcceptThenCloseDoesNotResetReconnectBackoff pins G-N8: a server that
// completes the hello handshake and immediately closes must not reset the
// backoff, otherwise reconnects stay at the 300ms floor forever.
func TestAcceptThenCloseDoesNotResetReconnectBackoff(t *testing.T) {
	identity, err := device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	var handshakes atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		conn, err := websocket.Accept(w, req, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		if _, _, err := conn.Read(req.Context()); err != nil {
			return
		}
		handshakes.Add(1)
		data, err := json.Marshal(Message{Type: "hello_ok", Proto: 1, DeviceID: identity.ID})
		if err != nil {
			return
		}
		_ = conn.Write(req.Context(), websocket.MessageText, data)
		// Return at once: accept-then-close.
	}))
	defer srv.Close()
	if err := identity.SaveToken(srv.URL, "test-token"); err != nil {
		t.Fatal(err)
	}
	client := New(srv.URL, identity)
	ctx, cancel := context.WithTimeout(context.Background(), 2500*time.Millisecond)
	defer cancel()
	client.Run(ctx, "test", "windows", func(Message) {}, func(bool, error) {})
	if n := handshakes.Load(); n > 5 {
		t.Fatalf("accept-then-close produced %d handshakes in 2.5s; backoff was reset", n)
	}
	if n := handshakes.Load(); n < 2 {
		t.Fatalf("expected at least two reconnect attempts, got %d", n)
	}
}
