package ipc

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"testing"
	"time"
)

// dialRawHandshake performs a hello handshake and returns the decoded reply
// without requiring it to be OK.
func dialRawHandshake(t *testing.T, ctx context.Context, profile, role string, media bool) (*bufio.Reader, net.Conn, Response) {
	t.Helper()
	conn, err := Dial(ctx, profile, media)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	method := "hello"
	params := map[string]any{"role": role}
	if media {
		method = "media.hello"
	} else {
		params["profile"] = profile
		params["proto"] = 1
	}
	pb, _ := json.Marshal(params)
	req, _ := json.Marshal(Request{ID: "h1", Method: method, Params: pb})
	if err := WriteFrame(conn, Control, req); err != nil {
		t.Fatal(err)
	}
	r := bufio.NewReaderSize(conn, 64<<10)
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	kind, data, err := ReadFrame(r)
	if err != nil || kind != Control {
		t.Fatalf("handshake reply: kind=%d err=%v", kind, err)
	}
	var resp Response
	if err := json.Unmarshal(data, &resp); err != nil {
		t.Fatalf("decode handshake reply %q: %v", data, err)
	}
	return r, conn, resp
}

func handshakeFault(t *testing.T, resp Response) string {
	t.Helper()
	if resp.OK || resp.Error == nil {
		t.Fatalf("expected handshake fault, got ok=%v error=%v", resp.OK, resp.Error)
	}
	return resp.Error.Code
}

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func (s *Server) mediaCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.mediaPeersLocked()
}

func startLimitsServer(t *testing.T, ctx context.Context) *Server {
	t.Helper()
	profile := fmt.Sprintf("test-limits-%s-%d", t.Name(), os.Getpid())
	srv, err := Start(ctx, profile, &testIPCHandler{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(srv.Close)
	return srv
}

func TestIPCPerRoleControlQuota(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	profile := fmt.Sprintf("test-quota-%d", os.Getpid())
	srv, err := Start(ctx, profile, &testIPCHandler{})
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	// Two control peers per role are allowed; the third is told PEER_LIMIT
	// instead of being closed silently, and the existing role stays usable.
	_, _ = dialTestPeer(t, ctx, profile, UI, false)
	_, _ = dialTestPeer(t, ctx, profile, UI, false)
	_, thirdUI, resp := dialRawHandshake(t, ctx, profile, UI, false)
	if code := handshakeFault(t, resp); code != "PEER_LIMIT" {
		t.Fatalf("third UI control handshake fault = %q, want PEER_LIMIT", code)
	}
	_ = thirdUI.Close()
	if !srv.HasRole(UI) {
		t.Fatal("over-quota rejection dropped the existing UI role")
	}

	// The Host quota is independent of the UI quota.
	_, _ = dialTestPeer(t, ctx, profile, Host, false)
	_, _ = dialTestPeer(t, ctx, profile, Host, false)
	_, thirdHost, resp := dialRawHandshake(t, ctx, profile, Host, false)
	if code := handshakeFault(t, resp); code != "PEER_LIMIT" {
		t.Fatalf("third Host control handshake fault = %q, want PEER_LIMIT", code)
	}
	_ = thirdHost.Close()
	if !srv.HasRole(Host) {
		t.Fatal("over-quota rejection dropped the existing Host role")
	}
}

func TestIPCMediaQuotaEvictsOldest(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	profile := fmt.Sprintf("test-media-quota-%d", os.Getpid())
	srv, err := Start(ctx, profile, &testIPCHandler{})
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	// Keep one UI control peer so media handshakes are authenticated normally.
	_, _ = dialTestPeer(t, ctx, profile, UI, false)
	var oldest net.Conn
	for i := 0; i < maxMediaPeers; i++ {
		_, conn := dialTestPeer(t, ctx, profile, UI, true)
		if i == 0 {
			oldest = conn.(net.Conn)
		}
	}
	if got := srv.mediaCount(); got != maxMediaPeers {
		t.Fatalf("media peers = %d, want %d", got, maxMediaPeers)
	}

	// A fresh media pipe replaces the least recently active one instead of
	// being refused while idle media pipes hold the class quota.
	_, _ = dialTestPeer(t, ctx, profile, UI, true)
	_ = oldest.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, _, err := ReadFrame(bufio.NewReader(oldest)); err == nil {
		t.Fatal("oldest media peer still open after replacement")
	}
	waitFor(t, "evicted media peer removal", func() bool { return srv.mediaCount() == maxMediaPeers })
	if !srv.HasRole(UI) {
		t.Fatal("media replacement affected the UI control peer")
	}
}

func TestIPCSilentControlPeerIsReplaced(t *testing.T) {
	old := minControlEvictIdle
	minControlEvictIdle = 80 * time.Millisecond
	defer func() { minControlEvictIdle = old }()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	profile := fmt.Sprintf("test-control-evict-%d", os.Getpid())
	srv, err := Start(ctx, profile, &testIPCHandler{})
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	firstR, _ := dialTestPeer(t, ctx, profile, UI, false)
	_, _ = dialTestPeer(t, ctx, profile, UI, false)
	// While both peers are recently active a third is refused.
	_, _, resp := dialRawHandshake(t, ctx, profile, UI, false)
	if code := handshakeFault(t, resp); code != "PEER_LIMIT" {
		t.Fatalf("active quota handshake fault = %q, want PEER_LIMIT", code)
	}
	time.Sleep(150 * time.Millisecond)
	// Once silent past minControlEvictIdle, the oldest peer is replaced.
	_, _ = dialTestPeer(t, ctx, profile, UI, false)
	if _, _, err := ReadFrame(firstR); err == nil {
		t.Fatal("idle UI control peer still open after replacement")
	}
	if !srv.HasRole(UI) {
		t.Fatal("UI role missing after replacing an idle peer")
	}
}

func TestIPCIdlePeersAreReaped(t *testing.T) {
	old := defaultPeerIdleTimeout
	defaultPeerIdleTimeout = 200 * time.Millisecond
	t.Cleanup(func() { defaultPeerIdleTimeout = old })

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	profile := fmt.Sprintf("test-idle-reap-%d", os.Getpid())
	srv, err := Start(ctx, profile, &testIPCHandler{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(srv.Close)

	_, _ = dialTestPeer(t, ctx, profile, UI, false)
	_, _ = dialTestPeer(t, ctx, profile, UI, true)
	// A Host control peer that keeps issuing requests must stay connected.
	hostR, hostPipe := dialTestPeer(t, ctx, profile, Host, false)
	hostConn := hostPipe.(net.Conn)

	stop := make(chan struct{})
	errCh := make(chan error, 1)
	go func() {
		for {
			select {
			case <-stop:
				return
			default:
			}
			if err := WriteFrame(hostConn, Control, []byte(`{"id":"p1","method":"device.info","params":{}}`)); err != nil {
				errCh <- err
				return
			}
			_ = hostConn.SetReadDeadline(time.Now().Add(2 * time.Second))
			if _, _, err := ReadFrame(hostR); err != nil {
				errCh <- err
				return
			}
			time.Sleep(50 * time.Millisecond)
		}
	}()

	waitFor(t, "idle UI control and media peers to be reaped", func() bool {
		return !srv.HasRole(UI) && srv.mediaCount() == 0
	})
	select {
	case err := <-errCh:
		close(stop)
		t.Fatalf("active Host peer was reaped: %v", err)
	default:
	}
	if !srv.HasRole(Host) {
		close(stop)
		t.Fatal("active Host peer was reaped")
	}
	close(stop)
	// After the keep-alive stops, that peer is reaped too.
	waitFor(t, "silent Host peer to be reaped", func() bool { return !srv.HasRole(Host) })
}
