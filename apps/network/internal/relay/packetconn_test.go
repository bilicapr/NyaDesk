package relay

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// credentialRecorder accepts relay WebSockets and keeps the Authorization
// headers it observed, so a test can prove what was (and was not) sent.
type credentialRecorder struct {
	mu      sync.Mutex
	headers []string
}

func (r *credentialRecorder) ServeHTTP(w http.ResponseWriter, req *http.Request) {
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

func (r *credentialRecorder) seen() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.headers...)
}

func (r *credentialRecorder) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.headers)
}

func TestDialAuthRejectsCredentialOutsideScope(t *testing.T) {
	rec := &credentialRecorder{}
	srv := httptest.NewServer(rec)
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	pc, _, err := DialAuth(ctx, srv.Client(), srv.URL, Auth{
		Token:  "device-token",
		Scope:  "https://signal.example",
		Source: CredentialDeviceToken,
	}, "1", "client", "peer")
	if !errors.Is(err, ErrCredentialScope) {
		t.Fatalf("DialAuth scope error = %v; want ErrCredentialScope", err)
	}
	if pc != nil {
		t.Fatal("a rejected dial returned a PacketConn")
	}
	if rec.count() != 0 {
		t.Fatalf("credential outside its scope reached the network: %v", rec.seen())
	}
}

func TestDialAuthRejectsMissingAndBlankCredentials(t *testing.T) {
	rec := &credentialRecorder{}
	srv := httptest.NewServer(rec)
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for _, auth := range []Auth{
		{Scope: srv.URL, Source: CredentialRelayToken},
		{Scope: "", Source: CredentialRelayToken, Token: "relay-secret"},
	} {
		if _, _, err := DialAuth(ctx, srv.Client(), srv.URL, auth, "1", "client", "peer"); err == nil {
			t.Fatalf("DialAuth(%+v) accepted a blank credential", auth)
		}
	}
	if rec.count() != 0 {
		t.Fatalf("a rejected dial reached the network: %v", rec.seen())
	}
}

func TestDialAuthPresentsCredentialScopedToRelayOrigin(t *testing.T) {
	rec := &credentialRecorder{}
	srv := httptest.NewServer(rec)
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	// Scope spelling differs from the endpoint (case, default port form, trailing
	// slash) but names the same origin.
	scope := strings.ToUpper(srv.URL[:strings.Index(srv.URL, "://")]) + srv.URL[strings.Index(srv.URL, "://"):] + "/"
	pc, remote, err := DialAuth(ctx, srv.Client(), srv.URL, Auth{
		Token:  "relay-secret",
		Scope:  scope,
		Source: CredentialRelayToken,
	}, "42", "host", "peer")
	if err != nil {
		t.Fatalf("DialAuth failed: %v", err)
	}
	defer pc.Close()
	if remote == nil || remote.String() != "relay://42/client" {
		t.Fatalf("remote = %v; want relay://42/client", remote)
	}
	headers := rec.seen()
	if len(headers) != 1 || headers[0] != "Bearer relay-secret" {
		t.Fatalf("relay observed %v; want exactly the scoped credential", headers)
	}
}

func TestDialLegacyWrapperScopesTokenToEndpoint(t *testing.T) {
	rec := &credentialRecorder{}
	srv := httptest.NewServer(rec)
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	pc, _, err := Dial(ctx, srv.Client(), srv.URL, "endpoint-token", "7", "client", "peer")
	if err != nil {
		t.Fatalf("Dial failed: %v", err)
	}
	defer pc.Close()
	if headers := rec.seen(); len(headers) != 1 || headers[0] != "Bearer endpoint-token" {
		t.Fatalf("relay observed %v; want the endpoint token", headers)
	}
}