package main

import (
	"context"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/session"
)

// F-11: allow_connections is exposed through settings.update/device.info,
// persisted on disk, and restored after a daemon restart.
func TestRPCAllowConnectionsPersistsAcrossRestart(t *testing.T) {
	a := newRPCTestDaemon(t)
	if !a.cfg.ConnectionsAllowed() {
		t.Fatal("new daemon defaults to disallowing connections")
	}
	info := rpcDeviceInfo(t, a)
	if info["allow_connections"] != true {
		t.Fatalf("device.info allow_connections = %v, want true", info["allow_connections"])
	}

	result, fault := callTestRPC(t, a, ipc.UI, "settings.update", `{"allow_connections":false}`)
	if fault != nil || result == nil {
		t.Fatalf("settings.update allow_connections=false = %#v, %v", result, fault)
	}
	a.mu.Lock()
	mem := a.cfg
	a.mu.Unlock()
	if mem.ConnectionsAllowed() {
		t.Fatal("in-memory cfg still allows connections")
	}
	disk, err := config.Load(a.dir)
	if err != nil {
		t.Fatal(err)
	}
	if disk.ConnectionsAllowed() || !reflect.DeepEqual(disk, mem) {
		t.Fatalf("disk cfg diverged from memory: disk=%+v mem=%+v", disk, mem)
	}
	if got := rpcDeviceInfo(t, a)["allow_connections"]; got != false {
		t.Fatalf("device.info allow_connections = %v after update, want false", got)
	}

	// Simulate a restart: a fresh daemon loads the persisted settings.
	restarted, err := newDaemon(t.Context(), a.dir, "RPC test", disk, a.id, slog.New(slog.NewTextHandler(io.Discard, nil)), false)
	if err != nil {
		t.Fatal(err)
	}
	if restarted.cfg.ConnectionsAllowed() {
		t.Fatal("restarted daemon lost allow_connections=false")
	}
	if got := rpcDeviceInfo(t, restarted)["allow_connections"]; got != false {
		t.Fatalf("restarted device.info allow_connections = %v, want false", got)
	}

	// Explicitly turning it back on is stored as true, not left as nil.
	if _, fault := callTestRPC(t, restarted, ipc.UI, "settings.update", `{"allow_connections":true}`); fault != nil {
		t.Fatalf("settings.update allow_connections=true: %v", fault)
	}
	disk, err = config.Load(a.dir)
	if err != nil {
		t.Fatal(err)
	}
	if disk.AllowConnections == nil || !*disk.AllowConnections || !disk.ConnectionsAllowed() {
		t.Fatalf("allow_connections=true was not persisted explicitly: %+v", disk.AllowConnections)
	}
	if got := rpcDeviceInfo(t, restarted)["allow_connections"]; got != true {
		t.Fatalf("device.info allow_connections = %v after re-enable, want true", got)
	}
}

func rpcDeviceInfo(t *testing.T, a *daemon) map[string]any {
	t.Helper()
	result, fault := callTestRPC(t, a, ipc.UI, "device.info", `{}`)
	if fault != nil {
		t.Fatalf("device.info fault: %v", fault)
	}
	info, ok := result.(map[string]any)
	if !ok {
		t.Fatalf("device.info result = %#v, want object", result)
	}
	return info
}

// D27: a settings.update that changes the UDP route must fail before writing
// anything when the session manager can no longer adopt the new path.
func TestRPCSettingsRouteChangeRefusedWhileManagerShutsDown(t *testing.T) {
	a := newRPCTestDaemon(t)
	ctx, cancel := context.WithCancel(context.Background())
	sm := session.NewOwned(ctx, punch.Sockets{}, nil, a.id, a, a.log, "")
	a.sessions.Store(sm)
	t.Cleanup(func() {
		a.sessions.Store(nil)
		sm.Close()
	})
	cancel()

	settingsPath := filepath.Join(a.dir, "settings.json")
	beforeFile, beforeErr := os.ReadFile(settingsPath)
	if beforeErr != nil && !os.IsNotExist(beforeErr) {
		t.Fatal(beforeErr)
	}
	beforeMem := a.cfg
	beforeDisk, err := config.Load(a.dir)
	if err != nil {
		t.Fatal(err)
	}

	params := `{"prefer_physical_udp":true,"allow_connections":false,"auto_accept":true}`
	result, fault := callTestRPC(t, a, ipc.UI, "settings.update", params)
	assertRPCFault(t, result, fault, "NOT_SUPPORTED", "session manager is shutting down")

	a.mu.Lock()
	mem := a.cfg
	a.mu.Unlock()
	if !reflect.DeepEqual(mem, beforeMem) {
		t.Fatalf("memory cfg changed after refused update: before=%+v after=%+v", beforeMem, mem)
	}
	disk, err := config.Load(a.dir)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(disk, beforeDisk) {
		t.Fatalf("disk cfg changed after refused update: before=%+v after=%+v", beforeDisk, disk)
	}
	afterFile, afterErr := os.ReadFile(settingsPath)
	if afterErr != nil && !os.IsNotExist(afterErr) {
		t.Fatal(afterErr)
	}
	if os.IsNotExist(beforeErr) != os.IsNotExist(afterErr) || string(afterFile) != string(beforeFile) {
		t.Fatalf("settings file was rewritten after refused update:\nbefore=%s\nafter=%s", beforeFile, afterFile)
	}
}

// D27: on a successful update memory and disk hold the same settings.
func TestRPCSettingsUpdateKeepsMemoryAndDiskInSync(t *testing.T) {
	a := newRPCTestDaemon(t)
	result, fault := callTestRPC(t, a, ipc.UI, "settings.update", `{"allow_connections":false,"auto_accept":true}`)
	if fault != nil || result == nil {
		t.Fatalf("settings.update = %#v, %v", result, fault)
	}
	a.mu.Lock()
	mem := a.cfg
	a.mu.Unlock()
	disk, err := config.Load(a.dir)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(mem, disk) {
		t.Fatalf("memory and disk diverged after successful update:\nmem =%+v\ndisk=%+v", mem, disk)
	}
	if mem.ConnectionsAllowed() || !mem.AutoAccept {
		t.Fatalf("updated settings not applied: %+v", mem)
	}
}
