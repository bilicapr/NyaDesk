package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"testing"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/session"
	"nyadesk/net/internal/signal"
)

type stubSignaler struct{}

func (stubSignaler) Send(context.Context, string, signal.Payload) error { return nil }

func dialTestRole(t *testing.T, ctx context.Context, profile, role string) (net.Conn, *bufio.Reader) {
	t.Helper()
	c, err := ipc.Dial(ctx, profile, false)
	if err != nil {
		t.Fatalf("dial %s: %v", role, err)
	}
	t.Cleanup(func() { c.Close() })
	req, _ := json.Marshal(ipc.Request{
		ID:     "hello-1",
		Method: "hello",
		Params: json.RawMessage(fmt.Sprintf(`{"role":%q,"profile":%q,"proto":1}`, role, profile)),
	})
	if err := ipc.WriteFrame(c, ipc.Control, req); err != nil {
		t.Fatalf("write hello %s: %v", role, err)
	}
	r := bufio.NewReader(c)
	kind, data, err := ipc.ReadFrame(r)
	if err != nil || kind != ipc.Control {
		t.Fatalf("read hello reply %s: kind=%d err=%v", role, kind, err)
	}
	var resp ipc.Response
	if err := json.Unmarshal(data, &resp); err != nil || !resp.OK {
		t.Fatalf("hello failed for %s: %s", role, data)
	}
	return c, r
}

func waitEvent(t *testing.T, c net.Conn, r *bufio.Reader, wantEvent string) map[string]any {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		_ = c.SetReadDeadline(deadline)
		kind, data, err := ipc.ReadFrame(r)
		if err != nil {
			t.Fatalf("reading %s: %v", wantEvent, err)
		}
		if kind != ipc.Control {
			continue
		}
		var env struct {
			Event string         `json:"event"`
			Data  map[string]any `json:"data"`
		}
		if json.Unmarshal(data, &env) == nil && env.Event == wantEvent {
			return env.Data
		}
	}
	t.Fatalf("timed out waiting for event %q", wantEvent)
	return nil
}

func TestUISessionAcceptEmitsSessionApprovedToHost(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	hostDir := t.TempDir()
	hostID, err := device.Load(hostDir)
	if err != nil {
		t.Fatal(err)
	}
	callerID, err := device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}

	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	cfg := config.Settings{
		ServerURL:    config.DefaultServer,
		AutoAccept:   true,
		AllowControl: true,
		FPS:          60,
		BitrateKbps:  8000,
		Resolution:   "auto",
		Codec:        "h264",
	}
	app, err := newDaemon(ctx, hostDir, "Host-PC", cfg, hostID, log, false)
	if err != nil {
		t.Fatal(err)
	}

	sockets, err := punch.Open(0)
	if err != nil {
		t.Fatal(err)
	}
	defer sockets.Close()
	transport, err := quicx.New(ctx, sockets, hostID)
	if err != nil {
		t.Fatal(err)
	}
	defer transport.Close()
	sm := session.New(ctx, sockets, transport, hostID, app, log, "")
	app.sessions.Store(sm)
	defer sm.Close()

	profile := fmt.Sprintf("test-auth-%d", os.Getpid())
	ep, err := ipc.Start(ctx, profile, app)
	if err != nil {
		t.Fatal(err)
	}
	app.endpoint.Store(ep)
	defer ep.Close()

	if ep.HasRole(ipc.UI) {
		t.Fatal("expected HasRole(ui)=false before UI connects")
	}

	hostConn, hostReader := dialTestRole(t, ctx, profile, ipc.Host)
	uiConn, uiReader := dialTestRole(t, ctx, profile, ipc.UI)

	if !ep.HasRole(ipc.UI) || !ep.HasRole(ipc.Host) {
		t.Fatalf("expected both roles online: ui=%v host=%v", ep.HasRole(ipc.UI), ep.HasRole(ipc.Host))
	}

	// Deliver an offer without a pairing code -> must go to BOTH Host and UI with requires_approval=true.
	sm.Signal(stubSignaler{}, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "2026",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "",
		FromName:        "Caller-Box",
		FromPlatform:    "Windows",
		FromPublicIP:    "198.51.100.77",
	}, "", nil, session.Policy{
		AutoAccept:        true,
		AllowControl:      true,
		FPS:               60,
		BitrateKbps:       8000,
		Resolution:        "auto",
		Codec:             "h264",
		ActivePairingCode: "112233",
		UIOnline:          ep.HasRole(ipc.UI),
	})

	hostIncoming := waitEvent(t, hostConn, hostReader, "session.incoming")
	if hostIncoming["requires_approval"] != true || hostIncoming["auto_accept"] != false {
		t.Fatalf("unexpected host incoming: %+v", hostIncoming)
	}
	uiIncoming := waitEvent(t, uiConn, uiReader, "session.incoming")
	if uiIncoming["from_public_ip"] != "198.51.100.77" || uiIncoming["from_name"] != "Caller-Box" || uiIncoming["from_platform"] != "Windows" {
		t.Fatalf("unexpected ui incoming: %+v", uiIncoming)
	}

	// UI calls session.accept -> must succeed and emit session.approved to Host.
	_, fault := app.Call(ctx, ipc.UI, ipc.Request{
		ID:     "acc-1",
		Method: "session.accept",
		Params: json.RawMessage(`{"session_id":"2026","allow":{"view":true,"control":false}}`),
	})
	if fault != nil {
		t.Fatalf("UI session.accept failed: %+v", fault)
	}

	approved := waitEvent(t, hostConn, hostReader, "session.approved")
	if approved["session_id"] != "2026" {
		t.Fatalf("session.approved session_id = %v, want 2026", approved["session_id"])
	}
	allowMap, ok := approved["allow"].(map[string]any)
	if !ok || allowMap["view"] != true || allowMap["control"] != false {
		t.Fatalf("session.approved allow = %+v, want view=true control=false", approved["allow"])
	}
}

func TestUISessionRejectTransitionsHostToFailed(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	hostDir := t.TempDir()
	hostID, err := device.Load(hostDir)
	if err != nil {
		t.Fatal(err)
	}
	callerID, err := device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}

	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	app, err := newDaemon(ctx, hostDir, "Host-PC", config.Settings{ServerURL: config.DefaultServer}, hostID, log, false)
	if err != nil {
		t.Fatal(err)
	}

	sm := session.New(ctx, punch.Sockets{}, nil, hostID, app, log, "")
	app.sessions.Store(sm)
	defer sm.Close()

	profile := fmt.Sprintf("test-rej-%d", os.Getpid())
	ep, err := ipc.Start(ctx, profile, app)
	if err != nil {
		t.Fatal(err)
	}
	app.endpoint.Store(ep)
	defer ep.Close()

	hostConn, hostReader := dialTestRole(t, ctx, profile, ipc.Host)
	_, _ = dialTestRole(t, ctx, profile, ipc.UI)

	sm.Signal(stubSignaler{}, callerID.ID, signal.Payload{
		Kind:            "offer",
		SessionID:       "2027",
		CertFingerprint: device.CertFingerprint(callerID.Public),
		PairingCode:     "",
	}, "", nil, session.Policy{UIOnline: true, AllowControl: true})

	_ = waitEvent(t, hostConn, hostReader, "session.incoming")

	_, fault := app.Call(ctx, ipc.UI, ipc.Request{
		ID:     "rej-1",
		Method: "session.reject",
		Params: json.RawMessage(`{"session_id":"2027","reason":"对方拒绝了连接请求"}`),
	})
	if fault != nil {
		t.Fatalf("UI session.reject failed: %+v", fault)
	}

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		ev := waitEvent(t, hostConn, hostReader, "session.state")
		if ev["session_id"] == "2027" && ev["state"] == "failed" {
			return
		}
	}
	t.Fatal("did not observe host session.state=failed after UI reject")
}

func TestPhysicalUDPPreferencePersists(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	id, err := device.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := config.Load(dir)
	if err != nil || cfg.PreferPhysicalUDP {
		t.Fatalf("expected the default system route: %+v, %v", cfg, err)
	}
	app, err := newDaemon(ctx, dir, "test", cfg, id, slog.New(slog.NewTextHandler(io.Discard, nil)), false)
	if err != nil {
		t.Fatal(err)
	}
	check := func(want bool) {
		t.Helper()
		got, err := config.Load(dir)
		if err != nil || got.PreferPhysicalUDP != want {
			t.Fatalf("saved preference = %t, want %t (error %v)", got.PreferPhysicalUDP, want, err)
		}
		info, fault := app.Call(ctx, ipc.UI, ipc.Request{Method: "device.info"})
		if fault != nil || info.(map[string]any)["prefer_physical_udp"] != want {
			t.Fatalf("device.info does not report the saved preference %t: %+v (%+v)", want, info, fault)
		}
	}
	update := func(params string) {
		t.Helper()
		_, fault := app.Call(ctx, ipc.UI, ipc.Request{Method: "settings.update", Params: json.RawMessage(params)})
		if fault != nil {
			t.Fatal(fault)
		}
	}
	update(`{"prefer_physical_udp":true}`)
	check(true)
	update(`{"fps":30}`)
	check(true)
	update(`{"prefer_physical_udp":false}`)
	check(false)
}

func TestDaemonStopsAfterUIDisconnects(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	dir := t.TempDir()
	id, err := device.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	app, err := newDaemon(ctx, dir, "test", config.Settings{ServerURL: config.DefaultServer}, id, log, false)
	if err != nil {
		t.Fatal(err)
	}
	app.uiExitDelay = 50 * time.Millisecond
	stopped := make(chan struct{})
	app.cancel = func() {
		select {
		case <-stopped:
		default:
			close(stopped)
		}
		cancel()
	}

	profile := fmt.Sprintf("test-ui-exit-%d", os.Getpid())
	ep, err := ipc.Start(ctx, profile, app)
	if err != nil {
		t.Fatal(err)
	}
	app.endpoint.Store(ep)
	defer ep.Close()

	uiConn, _ := dialTestRole(t, ctx, profile, ipc.UI)
	if !app.uiSeen.Load() {
		t.Fatal("expected the daemon to record the attached UI")
	}
	uiConn.Close()

	select {
	case <-stopped:
	case <-time.After(3 * time.Second):
		t.Fatal("daemon did not stop after its UI disappeared")
	}
}

func TestDaemonStaysWhenUINeverAttached(t *testing.T) {
	dir := t.TempDir()
	id, err := device.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	app, err := newDaemon(context.Background(), dir, "test", config.Settings{ServerURL: config.DefaultServer}, id, log, false)
	if err != nil {
		t.Fatal(err)
	}
	app.uiExitDelay = 20 * time.Millisecond
	stopped := make(chan struct{}, 1)
	app.cancel = func() { stopped <- struct{}{} }

	app.Disconnected(ipc.UI)
	select {
	case <-stopped:
		t.Fatal("a daemon that never served a UI must not stop itself")
	case <-time.After(200 * time.Millisecond):
	}
}

func TestDaemonSurvivesUIRestartWithinGrace(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	dir := t.TempDir()
	id, err := device.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	app, err := newDaemon(ctx, dir, "test", config.Settings{ServerURL: config.DefaultServer}, id, log, false)
	if err != nil {
		t.Fatal(err)
	}
	app.uiExitDelay = 400 * time.Millisecond
	stopped := make(chan struct{}, 1)
	app.cancel = func() { stopped <- struct{}{}; cancel() }

	profile := fmt.Sprintf("test-ui-restart-%d", os.Getpid())
	ep, err := ipc.Start(ctx, profile, app)
	if err != nil {
		t.Fatal(err)
	}
	app.endpoint.Store(ep)
	defer ep.Close()

	first, _ := dialTestRole(t, ctx, profile, ipc.UI)
	first.Close()
	time.Sleep(50 * time.Millisecond)
	second, _ := dialTestRole(t, ctx, profile, ipc.UI)
	defer second.Close()

	select {
	case <-stopped:
		t.Fatal("daemon stopped even though a UI reattached within the grace period")
	case <-time.After(700 * time.Millisecond):
	}
}
