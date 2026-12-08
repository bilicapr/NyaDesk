package main

import (
	"context"
	"errors"
	"math/rand/v2"
	"strings"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/signal"
)

func (a *daemon) triggerPairingRotate() {
	select {
	case a.rotatePairing <- struct{}{}:
	default:
	}
}

// pairingTTL picks how long a freshly minted code lives. The hourly and daily
// policies rotate by letting the old code expire, so its lifetime has to cover
// the whole interval plus a grace period. after_session rotates explicitly and
// only renews in between, so a short lifetime is enough there.
func pairingTTL(refresh string) time.Duration {
	switch refresh {
	case "1h":
		return time.Hour + 5*time.Minute
	case "12h":
		return 12*time.Hour + 5*time.Minute
	case "24h", "off":
		return 24*time.Hour + 5*time.Minute
	default: // after_session
		return 5 * time.Minute
	}
}

// pairingPolicy resolves the refresh knobs, falling back to the historical
// behaviour for settings files written before these options existed.
func pairingPolicy(cfg config.Settings) (refresh, mode, custom string) {
	refresh, mode = cfg.PairingRefresh, cfg.PairingMode
	if refresh == "" {
		refresh = "after_session"
	}
	if mode == "" {
		mode = "temporary"
	}
	custom = strings.TrimSpace(cfg.PairingCustomCode)
	if (mode == "custom" || mode == "both") && custom == "" {
		mode = "temporary"
	}
	return refresh, mode, custom
}

// pairingLoop keeps an active pairing code ready on demand (when UI or auto-accept
// host is attached), rotates it after a remote-control session ends, and applies
// exponential backoff with jitter on errors/RATE_LIMITED to prevent retry storms.
// The rotation cadence and the code flavour follow the user's refresh policy.
func (a *daemon) pairingLoop() {
	if !a.enableSignal {
		return
	}
	var renewTimer *time.Timer
	var renewC <-chan time.Time
	resetRenew := func(wait time.Duration) {
		if renewTimer != nil {
			renewTimer.Stop()
			renewTimer = nil
			renewC = nil
		}
		if wait <= 0 {
			return
		}
		renewTimer = time.NewTimer(wait)
		renewC = renewTimer.C
	}
	scheduleBeforeExpiry := func(expiresAtMs int64) {
		if expiresAtMs <= 0 {
			resetRenew(0)
			return
		}
		wait := time.Until(time.UnixMilli(expiresAtMs)) - 30*time.Second
		if wait < 30*time.Second {
			wait = 30 * time.Second
		}
		resetRenew(wait)
	}
	defer func() {
		if renewTimer != nil {
			renewTimer.Stop()
		}
	}()

	failures := 0
	for {
		forced := false
		select {
		case <-a.ctx.Done():
			return
		case <-a.rotatePairing:
			forced = true
		case <-renewC:
		}
		a.mu.Lock()
		client := a.client
		curCode := a.pairingCode
		curExp := a.pairingExpires
		secondary, revision := a.customPairing, a.pairingRevision
		cfg := a.cfg
		a.mu.Unlock()
		if client == nil || !client.Connected() {
			continue
		}
		// Only auto-renew when a local UI or auto-accept Host actually needs a live code.
		ep := a.endpoint.Load()
		needCode := ep != nil && (ep.HasRole(ipc.UI) || (ep.HasRole(ipc.Host) && cfg.AutoAccept))
		if !forced && !needCode {
			resetRenew(60 * time.Second)
			continue
		}
		refresh, mode, custom := pairingPolicy(cfg)
		refreshBy := time.Now().Add(45 * time.Second)
		var customDeadline int64
		if mode == "both" {
			customDeadline = secondary.ExpiresAt
			if secondary.CodeAt(refreshBy) != custom {
				regCtx, cancelReg := context.WithTimeout(a.ctx, 8*time.Second)
				registered, regErr := client.CreatePairingOpts(regCtx, signal.PairingRequest{
					TTLMs: pairingTTL("24h").Milliseconds(), Code: custom,
				})
				cancelReg()
				if regErr != nil {
					a.log.Warn("custom pairing code registration failed", "error", regErr)
					// Retry in a minute using the same 30-second expiry margin.
					customDeadline = time.Now().Add(90 * time.Second).UnixMilli()
				} else if !a.storeCustomPairing(client, revision, registered) {
					continue
				} else {
					customDeadline = registered.ExpiresAt
				}
			}
		}
		schedulePairings := func(primaryDeadline int64) {
			if customDeadline > 0 && (primaryDeadline == 0 || customDeadline < primaryDeadline) {
				primaryDeadline = customDeadline
			}
			scheduleBeforeExpiry(primaryDeadline)
		}
		if !forced && curExp > refreshBy.UnixMilli() {
			schedulePairings(curExp)
			continue
		}
		ttl := pairingTTL(refresh)
		req := signal.PairingRequest{TTLMs: ttl.Milliseconds()}
		switch {
		case mode == "custom":
			req.Code = custom
		case forced:
			// Mint a fresh temporary code for the refresh button or session end.
		case curCode != "" && (refresh == "after_session" || refresh == "off"):
			// Keep the current code alive; it is only replaced on rotation.
			req.Code = curCode
			req.Renew = true
		}
		reqCtx, cancel := context.WithTimeout(a.ctx, 8*time.Second)
		res, err := client.CreatePairingOpts(reqCtx, req)
		cancel()
		if err != nil && req.Renew && signal.ErrorCode(err) == "PAIR_CODE_INVALID" {
			// The code was consumed by a successful pairing; mint a new one.
			reqCtx, cancel = context.WithTimeout(a.ctx, 8*time.Second)
			res, err = client.CreatePairingOpts(reqCtx, signal.PairingRequest{TTLMs: req.TTLMs})
			cancel()
		}
		if err != nil {
			failures++
			baseWait := 5 * time.Second
			if signal.ErrorCode(err) == "RATE_LIMITED" || signal.ErrorCode(err) == "PAIR_CODE_TAKEN" {
				baseWait = 30 * time.Second
			}
			wait := baseWait << min(failures-1, 4)
			if wait > 120*time.Second {
				wait = 120 * time.Second
			}
			// Add 0-25% jitter so clients behind a shared corporate NAT desynchronize.
			jitter := time.Duration(rand.Int64N(int64(wait/4) + 1))
			a.log.Warn("auto pairing refresh failed", "error", err, "retry_in", (wait + jitter).Round(time.Millisecond))
			resetRenew(wait + jitter)
			continue
		}
		failures = 0
		if a.storePairing(client, revision, res, true) {
			schedulePairings(res.ExpiresAt)
		}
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
	refresh, mode, custom := pairingPolicy(cfg)
	opts := signal.PairingRequest{TTLMs: pairingTTL(refresh).Milliseconds()}
	if mode == "custom" {
		opts.Code = custom
	}
	result, err := client.CreatePairingOpts(ctx, opts)
	if err != nil {
		return rpcFailure(signal.ErrorCode(err), err.Error())
	}
	if !a.storePairing(client, revision, result, false) {
		return rpcFailure("SIGNAL_REJECTED", errPairingServerChanged.Error())
	}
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
func (a *daemon) storePairing(client *signal.Client, revision uint64, res signal.Pairing, notify bool) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.client != client || a.pairingRevision != revision {
		return false
	}
	a.pairingCode, a.pairingExpires = res.Code, res.ExpiresAt
	if notify {
		a.Event(ipc.UI, "pairing.updated", res)
	}
	return true
}

func (a *daemon) storeCustomPairing(client *signal.Client, revision uint64, res signal.Pairing) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.client != client || a.pairingRevision != revision {
		return false
	}
	a.customPairing = res
	return true
}
