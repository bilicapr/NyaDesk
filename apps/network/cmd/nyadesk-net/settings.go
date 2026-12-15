package main

import (
	"context"
	"errors"
	"slices"
	"strings"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/pairing"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

// Omitted fields leave settings unchanged, while explicit false and [] values
// must be applied.
type settingsPatch struct {
	ServerURL         *string   `json:"server_url"`
	STUN              *[]string `json:"stun"`
	AutoAccept        *bool     `json:"auto_accept"`
	AllowControl      *bool     `json:"allow_control"`
	AllowConnections  *bool     `json:"allow_connections"`
	FPS               *int      `json:"fps"`
	BitrateKbps       *int      `json:"bitrate_kbps"`
	Resolution        *string   `json:"resolution"`
	Codec             *string   `json:"codec"`
	AllowInsecureHTTP *bool     `json:"allow_insecure_http"`
	PreferPhysicalUDP *bool     `json:"prefer_physical_udp"`
	EnableRelay       *bool     `json:"enable_relay"`
	RelayURL          *string   `json:"relay_url"`
	RelayToken        *string   `json:"relay_token"`
	PairingRefresh    *string   `json:"pairing_refresh"`
	PairingMode       *string   `json:"pairing_mode"`
	PairingCustomCode *string   `json:"pairing_custom_code"`
}

func (a *daemon) rpcUpdateSettings(_ context.Context, _ string, req ipc.Request) (any, *ipc.Fault) {
	var p settingsPatch
	if !decodeRPCObject(req.Params, &p) {
		return rpcFailure("NOT_SUPPORTED", "invalid settings parameters")
	}
	if err := a.updateSettings(p); err != nil {
		return rpcFailure("NOT_SUPPORTED", err.Error())
	}
	return struct{}{}, nil
}

func (p settingsPatch) apply(next config.Settings) config.Settings {
	if p.ServerURL != nil {
		next.ServerURL = strings.TrimRight(*p.ServerURL, "/")
	}
	if p.STUN != nil {
		next.STUN = *p.STUN
	}
	if p.AutoAccept != nil {
		next.AutoAccept = *p.AutoAccept
	}
	if p.AllowControl != nil {
		next.AllowControl = *p.AllowControl
	}
	if p.AllowConnections != nil {
		v := *p.AllowConnections
		next.AllowConnections = &v
	}
	if p.FPS != nil {
		next.FPS = *p.FPS
	}
	if p.BitrateKbps != nil {
		next.BitrateKbps = *p.BitrateKbps
	}
	if p.Resolution != nil {
		next.Resolution = *p.Resolution
	}
	if p.Codec != nil {
		next.Codec = *p.Codec
	}
	if p.AllowInsecureHTTP != nil {
		next.AllowInsecureHTTP = *p.AllowInsecureHTTP
	}
	if p.PreferPhysicalUDP != nil {
		next.PreferPhysicalUDP = *p.PreferPhysicalUDP
	}
	if p.EnableRelay != nil {
		v := *p.EnableRelay
		next.EnableRelay = &v
	}
	if p.RelayURL != nil {
		next.RelayURL = strings.TrimRight(*p.RelayURL, "/")
	}
	if p.RelayToken != nil {
		next.RelayToken = strings.TrimSpace(*p.RelayToken)
	}
	if p.PairingRefresh != nil {
		next.PairingRefresh = *p.PairingRefresh
	}
	if p.PairingMode != nil {
		next.PairingMode = *p.PairingMode
	}
	if p.PairingCustomCode != nil {
		next.PairingCustomCode = strings.TrimSpace(*p.PairingCustomCode)
	}
	return next
}

func (a *daemon) updateSettings(p settingsPatch) error {
	// An empty patch (including omitted params normalized by IPC) does not write settings.
	if p == (settingsPatch{}) {
		return nil
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	next := p.apply(a.cfg)
	if err := next.Validate(); err != nil {
		// Validation errors can quote user-supplied values (e.g. a STUN address).
		return errors.New("invalid settings values")
	}
	routeChanged := next.PreferPhysicalUDP != a.cfg.PreferPhysicalUDP
	stunChanged := !slices.Equal(next.STUN, a.cfg.STUN)
	sm := a.sessions.Load()
	// Refuse before touching the UDP sockets or on-disk settings when the
	// session manager can no longer take ownership of a new network path.
	if routeChanged && sm != nil && !sm.NetworkReplaceable() {
		return errors.New("session manager is shutting down")
	}
	var sockets punch.Sockets
	var transport *quicx.Transport
	if routeChanged && sm != nil {
		var err error
		sockets, transport, err = a.openP2P(a.p2pPort, next.PreferPhysicalUDP)
		if err != nil && a.p2pPort != 0 {
			// The old path still owns the requested port. Advertise fresh
			// ephemeral sockets rather than disrupting its active sessions.
			a.log.Warn("could not reuse configured UDP port during route change", "port", a.p2pPort, "error", err)
			sockets, transport, err = a.openP2P(0, next.PreferPhysicalUDP)
		}
		if err != nil {
			a.log.Warn("could not update UDP routing", "error", err)
			return errors.New("could not update UDP routing")
		}
		defer func() {
			if transport != nil {
				transport.Close()
				sockets.Close()
			}
		}()
	}
	if err := next.Save(a.dir); err != nil {
		a.log.Warn("could not save settings", "error", err)
		return errors.New("could not save settings")
	}
	if transport != nil {
		if sm.ReplaceNetwork(sockets, transport) {
			transport = nil // transferred to the session manager
			a.log.Info("p2p udp routing updated for new sessions", "prefer_physical_udp", next.PreferPhysicalUDP)
		} else {
			// The manager stopped between the pre-check and Save. The settings
			// are already on disk: still commit them to a.cfg so memory cannot
			// diverge from disk, and let the deferred cleanup close the new
			// sockets/transport that nobody adopted.
			a.log.Warn("session manager stopped before applying UDP routing")
		}
	}
	if sm != nil && (routeChanged || stunChanged) {
		sm.RefreshSTUN(next.STUN)
	}
	serverChanged := next.ServerURL != a.cfg.ServerURL
	// Switching flavour or cadence should show up at once instead of at the
	// next scheduled rotation.
	codesChanged := next.PairingMode != a.cfg.PairingMode || next.PairingCustomCode != a.cfg.PairingCustomCode
	pairingChanged := codesChanged || next.PairingRefresh != a.cfg.PairingRefresh
	a.cfg = next
	if a.client != nil {
		// Apply a changed relay credential to the live signaling client so the next
		// relay dial uses it without forcing a reconnect.
		a.client.SetRelayToken(next.RelayToken)
	}
	if pairingChanged || serverChanged {
		a.pairingRevision++
	}
	if codesChanged || serverChanged {
		// Do not keep accepting an old secret while the replacement is registered.
		a.pairingCode, a.pairingExpires = "", 0
		a.customPairing = signal.Pairing{}
		a.Event(ipc.UI, "pairing.updated", signal.Pairing{})
	}
	if serverChanged {
		// Codes belong to their issuing server and must not authorize offers on
		// a different server while a new code is being registered.
		a.client = nil
		select {
		case a.reload <- struct{}{}:
		default:
		}
	}
	if pairingChanged {
		a.pairingMaintenance.Notify(pairing.PolicyChanged)
	}
	return nil
}
