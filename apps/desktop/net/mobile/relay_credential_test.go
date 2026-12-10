package mobile

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"nyadesk/net/internal/config"
	"nyadesk/net/internal/signal"
)

// mobileRelayRecorder accepts relay WebSockets and records the Authorization
// header of every dial so a test can prove which credential (if any) was sent.
type mobileRelayRecorder struct {
	mu      sync.Mutex
	headers []string
}

func (r *mobileRelayRecorder) record(req *http.Request) {
	r.mu.Lock()
	r.headers = append(r.headers, req.Header.Get("Authorization"))
	r.mu.Unlock()
}

func (r *mobileRelayRecorder) serveRelay(w http.ResponseWriter, req *http.Request) {
	r.record(req)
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

func (r *mobileRelayRecorder) ServeHTTP(w http.ResponseWriter, req *http.Request) { r.serveRelay(w, req) }

func (r *mobileRelayRecorder) seen() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.headers...)
}

func (r *mobileRelayRecorder) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.headers)
}

// TestEngineRelayCredentialBoundary covers the mobile entry point: a relay on
// another origin needs the explicit relay_token, the signaling device token never
// travels there, and unsetting relay_url keeps the previous same-origin behavior.
func TestEngineRelayCredentialBoundary(t *testing.T) {
	const (
		relaySecret = "relay-secret"
		relayNext   = "relay-secret-2"
	)
	// The signaling origin serves the mock signaling API and also answers the
	// same-origin /v1/relay dial, recording the credential it receives.
	sigServer := newTestSignalServer()
	signalRec := &mobileRelayRecorder{}
	signalSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.URL.Path == "/v1/relay" {
			signalRec.serveRelay(w, req)
			return
		}
		sigServer.ServeHTTP(w, req)
	}))
	defer signalSrv.Close()

	// The relay lives on another origin.
	relayRec := &mobileRelayRecorder{}
	relaySrv := httptest.NewServer(relayRec)
	defer relaySrv.Close()

	dir := t.TempDir()
	// Settings are on disk before Start so the first signaling client is built
	// with the cross-origin relay credential.
	settings, err := config.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	settings.ServerURL = signalSrv.URL
	settings.STUN = nil
	settings.RelayURL = relaySrv.URL
	settings.RelayToken = relaySecret
	if err := settings.Save(dir); err != nil {
		t.Fatal(err)
	}

	rec := newTestRecorder()
	eng, err := Start(Config{
		DataDir:    dir,
		DeviceName: "Pixel-Relay",
		Platform:   "android",
		LogWriter:  io.Discard,
	}, rec)
	if err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	defer eng.Close()
	rec.waitEvent(t, 5*time.Second, func(e testEvent) bool {
		return e.event == "device.status" && e.data["online"] == true
	})

	eng.mu.Lock()
	client := eng.client
	deviceToken := eng.id.Token(signalSrv.URL)
	eng.mu.Unlock()
	if client == nil {
		t.Fatal("engine has no signaling client")
	}
	if deviceToken == "" {
		t.Fatal("engine never registered a device token")
	}

	info := func() map[string]any {
		t.Helper()
		raw := eng.CallJSON(context.Background(), RoleUI, "device.info", []byte(`{}`))
		var env struct {
			OK     bool           `json:"ok"`
			Result map[string]any `json:"result"`
		}
		if err := json.Unmarshal(raw, &env); err != nil || !env.OK {
			t.Fatalf("device.info failed: %s", raw)
		}
		return env.Result
	}
	update := func(params string) {
		t.Helper()
		if _, fault := eng.Call(context.Background(), RoleUI, "settings.update", json.RawMessage(params)); fault != nil {
			t.Fatalf("settings.update(%s) failed: %+v", params, fault)
		}
	}

	// 1. Creation path: the configured credential is used for the cross-origin relay.
	res := info()
	if res["relay_cross_origin"] != true || res["relay_token_configured"] != true {
		t.Fatalf("device.info relay state = %+v", res)
	}
	if _, leaked := res["relay_token"]; leaked {
		t.Fatalf("device.info exposed the relay credential: %+v", res)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	pc, _, err := client.DialRelay(ctx, relaySrv.URL, "1", "client", "peer")
	if err != nil {
		t.Fatalf("cross-origin relay dial failed: %v", err)
	}
	pc.Close()
	if got := relayRec.seen(); len(got) != 1 || got[0] != "Bearer "+relaySecret {
		t.Fatalf("cross-origin relay saw %v; want only the relay credential", got)
	}
	if signalRec.count() != 0 {
		t.Fatalf("relay credential leaked to the signaling origin: %v", signalRec.seen())
	}

	// 2. Update path: clearing the credential refuses the same relay, unsent.
	update(`{"relay_token":""}`)
	res = info()
	if res["relay_token_configured"] != false || res["relay_cross_origin"] != true {
		t.Fatalf("cleared relay credential state = %+v", res)
	}
	_, _, err = client.DialRelay(ctx, relaySrv.URL, "2", "client", "peer")
	if signal.ErrorCode(err) != "RELAY_CREDENTIAL_REQUIRED" {
		t.Fatalf("cross-origin dial without a credential = %v; want RELAY_CREDENTIAL_REQUIRED", err)
	}
	if relayRec.count() != 1 {
		t.Fatalf("uncredentialed cross-origin dial reached the relay: %v", relayRec.seen())
	}

	// 3. Update path: a new credential reaches the live client without a restart.
	update(`{"relay_token":"` + relayNext + `"}`)
	pc, _, err = client.DialRelay(ctx, relaySrv.URL, "3", "host", "peer")
	if err != nil {
		t.Fatalf("dial after reconfiguring the credential failed: %v", err)
	}
	pc.Close()
	got := relayRec.seen()
	if len(got) != 2 || got[1] != "Bearer "+relayNext {
		t.Fatalf("cross-origin relay dials = %v; want the new relay credential", got)
	}
	for _, h := range got {
		if h == "Bearer "+deviceToken {
			t.Fatalf("cross-origin relay received the signaling device token: %v", got)
		}
	}

	// 4. Unset relay_url: falls back to the signaling origin, device token as before.
	update(`{"relay_url":""}`)
	res = info()
	if res["relay_cross_origin"] != false {
		t.Fatalf("unset relay_url state = %+v", res)
	}
	pc, _, err = client.DialRelay(ctx, "", "4", "client", "peer")
	if err != nil {
		t.Fatalf("default relay dial failed: %v", err)
	}
	pc.Close()
	signalHeaders := signalRec.seen()
	if len(signalHeaders) != 1 || signalHeaders[0] != "Bearer "+deviceToken {
		t.Fatalf("signaling-origin relay dials = %v; want the device token", signalHeaders)
	}
}