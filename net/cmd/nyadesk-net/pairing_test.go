package main

import (
	"errors"
	"fmt"
	"strings"
	"testing"

	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/pairing"
	"nyadesk/net/internal/signal"
)

func TestPairingResultsBoundToCurrentSignalingClient(t *testing.T) {
	a := newRPCTestDaemon(t)
	oldServer := a.cfg.ServerURL
	oldClient := signal.New(oldServer, a.id, a.log)
	a.client = oldClient
	oldPairing := signal.Pairing{Code: "123456", ExpiresAt: 12345}
	peer := signal.Peer{DeviceID: otherDeviceID(a.id.ID), Fingerprint: strings.Repeat("a", 64)}
	if !a.storePairing(oldClient, 0, oldPairing) {
		t.Fatal("current client's pairing code was not stored")
	}
	if err := a.savePeer(oldClient, oldServer, peer); err != nil {
		t.Fatal(err)
	}

	setServer := func(url string) {
		t.Helper()
		params := fmt.Sprintf(`{"server_url":%q}`, url)
		if _, fault := callTestRPC(t, a, ipc.UI, "settings.update", params); fault != nil {
			t.Fatal(fault)
		}
	}
	setServer("https://another-signal.example")
	result, fault := callTestRPC(t, a, ipc.UI, "device.info", `{}`)
	info, ok := result.(map[string]any)
	if fault != nil || !ok || info["pairing_code"] != "" || info["pairing_expires_at"] != int64(0) {
		t.Fatalf("device.info retained pairing info from the old server: %#v, %v", info, fault)
	}
	if a.storeMaintainedPairing(pairing.Snapshot{Client: oldClient}, oldPairing, false) {
		t.Fatal("rotation published a stale code after the server changed")
	}

	// Switching back to the same URL must not reauthorize the superseded
	// client, but any valid pin already persisted for the origin is retained.
	setServer(oldServer)
	a.client = signal.New(oldServer, a.id, a.log)
	if a.storePairing(oldClient, 0, oldPairing) {
		t.Fatal("a replaced client republished its code on the same server URL")
	}
	stalePeer := signal.Peer{DeviceID: peer.DeviceID, Fingerprint: strings.Repeat("b", 64)}
	if err := a.savePeer(oldClient, oldServer, stalePeer); !errors.Is(err, errPairingServerChanged) {
		t.Fatalf("stale pairing lookup was not rejected: %v", err)
	}
	pins, err := loadPeerPins(a.dir)
	if err != nil || pins[oldServer][peer.DeviceID] != peer.Fingerprint || a.pins[oldServer][peer.DeviceID] != peer.Fingerprint {
		t.Fatalf("stale lookup changed the stored pin: %v", err)
	}
}
