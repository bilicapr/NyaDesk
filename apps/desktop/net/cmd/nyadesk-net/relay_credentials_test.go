package main

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/signal"
)

// relayHeaderRecorder accepts relay WebSockets and records the Authorization
// header of every dial so a test can prove which credential (if any) was sent.
type relayHeaderRecorder struct {
	mu      sync.Mutex
	headers []string
}

func (r *relayHeaderRecorder) ServeHTTP(w http.ResponseWriter, req *http.Request) {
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

func (r *relayHeaderRecorder) seen() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.headers...)
}

func (r *relayHeaderRecorder) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.headers)
}

// TestRelayCredentialFollowsSignalingOrigin covers the desktop RPC entry point:
// relay_url on another origin needs an explicit relay_token, the signaling device
// token never travels there, and leaving relay_url unset keeps the previous
// same-origin behavior.
func TestRelayCredentialFollowsSignalingOrigin(t *testing.T) {
	const (
		deviceToken = "device-token"
		relaySecret = "relay-secret"
	)
	a := newRPCTestDaemon(t)

	signalRec := &relayHeaderRecorder{}
	signalSrv := httptest.NewServer(signalRec)
	defer signalSrv.Close()
	relayRec := &relayHeaderRecorder{}
	relaySrv := httptest.NewServer(relayRec)
	defer relaySrv.Close()

	update := func(params string) map[string]any {
		t.Helper()
		if _, fault := callTestRPC(t, a, ipc.UI, "settings.update", params); fault != nil {
			t.Fatalf("settings.update(%s) failed: %+v", params, fault)
		}
		return deviceInfo(t, a)
	}
	info := update(fmt.Sprintf(`{"server_url":%q,"stun":[]}`, signalSrv.URL))
	if info["relay_cross_origin"] != false || info["relay_token_configured"] != false {
		t.Fatalf("default relay settings = %+v; want same origin without a credential", info)
	}

	if err := a.id.SaveToken(signalSrv.URL, deviceToken); err != nil {
		t.Fatal(err)
	}
	// Mirror what the signaling loop installs for the current settings.
	a.client = signal.New(signalSrv.URL, a.id, a.log)
	a.client.SetRelayToken(a.cfg.RelayToken)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. Cross-origin relay without an explicit credential: refused, nothing sent.
	info = update(fmt.Sprintf(`{"relay_url":%q,"enable_relay":true}`, relaySrv.URL+"/"))
	if info["relay_cross_origin"] != true || info["relay_token_configured"] != false {
		t.Fatalf("cross-origin relay settings = %+v", info)
	}
	if _, leaked := info["relay_token"]; leaked {
		t.Fatalf("device.info exposed the relay credential: %+v", info)
	}
	_, _, err := a.client.DialRelay(ctx, a.cfg.EffectiveRelayURL(), "1", "client", "peer")
	if signal.ErrorCode(err) != "RELAY_CREDENTIAL_REQUIRED" {
		t.Fatalf("cross-origin dial error = %v; want RELAY_CREDENTIAL_REQUIRED", err)
	}
	if relayRec.count() != 0 {
		t.Fatalf("cross-origin relay received a request without a credential: %v", relayRec.seen())
	}

	// 2. An explicit credential (surrounding spaces are trimmed) authorizes the
	// cross-origin relay and is applied to the live signaling client.
	info = update(`{"relay_token":" relay-secret "}`)
	if info["relay_token_configured"] != true {
		t.Fatalf("relay_token was not applied: %+v", info)
	}
	pc, _, err := a.client.DialRelay(ctx, relaySrv.URL, "2", "client", "peer")
	if err != nil {
		t.Fatalf("cross-origin dial with a configured credential failed: %v", err)
	}
	pc.Close()
	if got := relayRec.seen(); len(got) != 1 || got[0] != "Bearer "+relaySecret {
		t.Fatalf("cross-origin relay saw %v; want only the relay credential", got)
	}

	// 3. Dropping relay_url returns to the signaling origin and the device token.
	info = update(`{"relay_url":""}`)
	if info["relay_cross_origin"] != false {
		t.Fatalf("relay_url reset did not restore the signaling origin: %+v", info)
	}
	before := signalRec.count()
	pc, _, err = a.client.DialRelay(ctx, a.cfg.EffectiveRelayURL(), "3", "host", "peer")
	if err != nil {
		t.Fatalf("default relay dial failed: %v", err)
	}
	pc.Close()
	got := signalRec.seen()
	if len(got) != before+1 || got[len(got)-1] != "Bearer "+deviceToken {
		t.Fatalf("default relay dials = %v; want the device token as before", got)
	}
	for _, h := range relayRec.seen() {
		if h == "Bearer "+deviceToken {
			t.Fatalf("cross-origin relay received the signaling device token: %v", relayRec.seen())
		}
	}
}

func deviceInfo(t *testing.T, a *daemon) map[string]any {
	t.Helper()
	result, fault := callTestRPC(t, a, ipc.UI, "device.info", `{}`)
	info, ok := result.(map[string]any)
	if fault != nil || !ok {
		t.Fatalf("device.info = %#v, %v", result, fault)
	}
	return info
}