package main

import (
	"context"
	"errors"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/pairing"
	"nyadesk/net/internal/signal"
)

func (a *daemon) pairingLoop() {
	if a.enableSignal {
		a.pairingMaintenance.Run(a.ctx, a.log, a.maintenanceSnapshot, a.storeMaintainedPairing)
	}
}

func (a *daemon) maintenanceSnapshot() pairing.Snapshot {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.client == nil || !a.client.Connected() {
		return pairing.Snapshot{}
	}
	ep := a.endpoint.Load()
	return pairing.Snapshot{
		Client: a.client, Revision: a.pairingRevision, Policy: pairing.PolicyFor(a.cfg),
		Primary: signal.Pairing{Code: a.pairingCode, ExpiresAt: a.pairingExpires}, Custom: a.customPairing,
		Needed: ep != nil && (ep.HasRole(ipc.UI) || (ep.HasRole(ipc.Host) && a.cfg.AutoAccept)),
	}
}

var errPairingServerChanged = errors.New("signaling server changed during pairing")

type pairingJoinParams struct {
	Code string `json:"code"`
	// Older UI callers attach a password; lookup uses only the pairing code.
	Password string `json:"password"`
}

func (a *daemon) rpcCreatePairing(ctx context.Context, _ string, req ipc.Request) (any, *ipc.Fault) {
	if !validNoRPCParams(req.Params) {
		return rpcFailure("NOT_SUPPORTED", "invalid pairing.create parameters")
	}
	client, cfg, revision := a.pairingSnapshot()
	if client == nil || !client.Connected() {
		return rpcFailure("DEVICE_OFFLINE", "signaling is disconnected")
	}
	opts := pairing.PolicyFor(cfg).NewRequest()
	result, err := client.CreatePairingOpts(ctx, opts)
	if err != nil {
		return rpcFailure(signal.ErrorCode(err), err.Error())
	}
	if result.CodeAt(time.Now()) == "" {
		return rpcFailure("PAIR_CODE_INVALID", "signaling returned an expired or empty pairing code")
	}
	if !a.storePairing(client, revision, result) {
		return rpcFailure("SIGNAL_REJECTED", errPairingServerChanged.Error())
	}
	a.pairingMaintenance.Notify(pairing.Check)
	return result, nil
}

func (a *daemon) rpcJoinPairing(ctx context.Context, _ string, req ipc.Request) (any, *ipc.Fault) {
	var p pairingJoinParams
	if !decodeRPCObject(req.Params, &p) || !config.ValidPairingCode(p.Code) {
		return rpcFailure("PAIR_CODE_INVALID", "expected six ASCII letters or digits in the pairing code")
	}
	client, cfg, _ := a.pairingSnapshot()
	if client == nil || !client.Connected() {
		return rpcFailure("DEVICE_OFFLINE", "signaling is disconnected")
	}
	peer, err := client.LookupPairing(ctx, p.Code)
	if err != nil {
		return rpcFailure(signal.ErrorCode(err), err.Error())
	}
	if err := a.savePeer(client, cfg.ServerURL, peer); err != nil {
		if errors.Is(err, errPairingServerChanged) {
			return rpcFailure("SIGNAL_REJECTED", errPairingServerChanged.Error())
		}
		a.log.Warn("could not save paired peer", "error", err)
		return rpcFailure("SIGNAL_REJECTED", "could not save paired peer")
	}
	return map[string]string{"device_id": peer.DeviceID, "fingerprint": peer.Fingerprint}, nil
}

func (a *daemon) pairingSnapshot() (*signal.Client, config.Settings, uint64) {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.client, a.cfg, a.pairingRevision
}

// Pairing operations perform network I/O outside the lock. Do not publish
// a result if its issuing client or applicable settings changed in flight.
func (a *daemon) storePairing(client *signal.Client, revision uint64, res signal.Pairing) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.client != client || a.pairingRevision != revision {
		return false
	}
	a.pairingCode, a.pairingExpires = res.Code, res.ExpiresAt
	return true
}

func (a *daemon) storeMaintainedPairing(s pairing.Snapshot, res signal.Pairing, secondary bool) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.client != s.Client || a.pairingRevision != s.Revision {
		return false
	}
	if secondary {
		a.customPairing = res
	} else {
		// A concurrent manual refresh may already have replaced this code.
		if a.pairingCode != s.Primary.Code || a.pairingExpires != s.Primary.ExpiresAt {
			return false
		}
		a.pairingCode, a.pairingExpires = res.Code, res.ExpiresAt
		a.Event(ipc.UI, "pairing.updated", res)
	}
	return true
}
