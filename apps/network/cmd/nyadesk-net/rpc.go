package main

import (
	"bytes"
	"context"
	"encoding/json"
	"runtime"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/pairing"
	"nyadesk/net/internal/signal"
)

type rpcRoles uint8

const (
	rpcUI rpcRoles = 1 << iota
	rpcHost
	rpcBoth = rpcUI | rpcHost
)

type rpcRoute struct {
	roles rpcRoles
	call  func(*daemon, context.Context, string, ipc.Request) (any, *ipc.Fault)
}

// These are IPC frontend roles, not remote session permissions. Keep the
// headless host/CLI's status and pairing.create calls, but only the UI changes
// local policy, looks up pairing codes or starts outgoing sessions.
var rpcRoutes = map[string]rpcRoute{
	"hello":           {rpcBoth, (*daemon).rpcHello},
	"device.info":     {rpcBoth, (*daemon).rpcDeviceInfo},
	"settings.update": {rpcUI, (*daemon).rpcUpdateSettings},
	"pairing.create":  {rpcBoth, (*daemon).rpcCreatePairing},
	"pairing.join":    {rpcUI, (*daemon).rpcJoinPairing},
	"session.connect": {rpcUI, (*daemon).rpcConnectSession},
	// The local UI can also end a session sharing this machine's desktop.
	"session.accept":       {rpcBoth, (*daemon).rpcAcceptSession},
	"session.reject":       {rpcBoth, (*daemon).rpcRejectSession},
	"session.close":        {rpcBoth, (*daemon).rpcCloseSession},
	"session.stop_sharing": {rpcUI, (*daemon).rpcStopSharing},
	"session.control":      {rpcBoth, (*daemon).rpcSessionControl},
}

func (a *daemon) Call(ctx context.Context, role string, req ipc.Request) (any, *ipc.Fault) {
	var caller rpcRoles
	switch role {
	case ipc.UI:
		caller = rpcUI
	case ipc.Host:
		caller = rpcHost
	default:
		return rpcFailure("PERMISSION_DENIED", "IPC role is not allowed")
	}
	route, ok := rpcRoutes[req.Method]
	if !ok {
		return rpcFailure("NOT_SUPPORTED", "unknown IPC method")
	}
	// Use the role bound by the IPC transport, never a role in params. Gate
	// before decoding or looking at backend state to avoid leaking it on denial.
	if route.roles&caller == 0 {
		return rpcFailure("PERMISSION_DENIED", "IPC role is not allowed")
	}
	return route.call(a, ctx, role, req)
}

func rpcFailure(code, message string) (any, *ipc.Fault) {
	return nil, &ipc.Fault{Code: code, Message: message}
}

// decodeRPCObject accepts extensible parameter objects, but rejects ambiguous
// top-level names before typed decoding (encoding/json otherwise matches fields
// case-insensitively and allows duplicates). In particular, ownership checks
// and forwarded session.control data must see one session_id and action.
func decodeRPCObject(raw json.RawMessage, dst any) bool {
	if len(raw) > ipc.MaxControl || !utf8.Valid(raw) {
		return false
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	if tok, err := dec.Token(); err != nil || tok != json.Delim('{') {
		return false
	}
	names := make(map[string]struct{})
	var value json.RawMessage
	for dec.More() {
		tok, err := dec.Token()
		name, ok := tok.(string)
		if err != nil || !ok {
			return false
		}
		name = foldRPCField(name)
		if _, duplicate := names[name]; duplicate {
			return false
		}
		names[name] = struct{}{}
		if dec.Decode(&value) != nil {
			return false
		}
	}
	// Unmarshal also checks the closing delimiter and rejects trailing data.
	return json.Unmarshal(raw, dst) == nil
}

func foldRPCField(name string) string {
	return strings.Map(func(r rune) rune {
		for {
			next := unicode.SimpleFold(r)
			if next <= r {
				return next
			}
			r = next
		}
	}, name)
}

// Parameterless calls have historically accepted omitted or null params as
// well as an object; unrelated object members are ignored for compatibility.
func validNoRPCParams(raw json.RawMessage) bool {
	return len(raw) == 0 || (len(raw) <= ipc.MaxControl && bytes.Equal(bytes.Trim(raw, " \t\r\n"), []byte("null"))) ||
		decodeRPCObject(raw, &struct{}{})
}

type helloParams struct {
	Role    string `json:"role"`
	Profile string `json:"profile"`
	Proto   int    `json:"proto"`
	Name    string `json:"name"`
}

func (a *daemon) rpcHello(_ context.Context, role string, req ipc.Request) (any, *ipc.Fault) {
	var p helloParams
	// The transport validates the profile against its endpoint. Here, verify
	// the typed request agrees with the bound role before triggering pairing.
	if !decodeRPCObject(req.Params, &p) || p.Role != role || !config.ValidProfile(p.Profile) {
		return rpcFailure("AUTH_FAILED", "invalid hello parameters")
	}
	if p.Proto != 1 {
		return rpcFailure("PROTO_UNSUPPORTED", "expected protocol 1")
	}
	a.mu.Lock()
	online := a.client != nil && a.client.Connected()
	needCode := role == ipc.UI || (role == ipc.Host && a.cfg.AutoAccept)
	a.mu.Unlock()
	if online && needCode {
		a.pairingMaintenance.Notify(pairing.Check)
	}
	return a.identityInfo(online), nil
}

func (a *daemon) identityInfo(online bool) map[string]any {
	return map[string]any{
		"device_id": a.id.ID, "name": a.name, "platform": runtime.GOOS,
		"version": version, "server_connected": online,
	}
}

func (a *daemon) rpcDeviceInfo(_ context.Context, _ string, req ipc.Request) (any, *ipc.Fault) {
	if !validNoRPCParams(req.Params) {
		return rpcFailure("NOT_SUPPORTED", "invalid device.info parameters")
	}
	a.mu.Lock()
	client, cfg := a.client, a.cfg
	pair := signal.Pairing{Code: a.pairingCode, ExpiresAt: a.pairingExpires}
	a.mu.Unlock()
	if pair.CodeAt(time.Now()) == "" {
		pair = signal.Pairing{}
	}
	result := a.identityInfo(client != nil && client.Connected())
	result["server_url"] = cfg.ServerURL
	result["stun"] = cfg.STUN
	result["auto_accept"] = cfg.AutoAccept
	result["allow_control"] = cfg.AllowControl
	result["allow_connections"] = cfg.ConnectionsAllowed()
	result["fps"] = cfg.FPS
	result["bitrate_kbps"] = cfg.BitrateKbps
	result["resolution"] = cfg.Resolution
	result["codec"] = cfg.Codec
	result["allow_insecure_http"] = cfg.AllowInsecureHTTP
	result["prefer_physical_udp"] = cfg.PreferPhysicalUDP
	result["enable_relay"] = cfg.RelayEnabled()
	result["relay_url"] = cfg.RelayURL
	// Never echo the credential; surface enough for the UI to warn before a dial
	// would be refused.
	result["relay_token_configured"] = cfg.RelayToken != ""
	result["relay_cross_origin"] = cfg.RelayCrossOrigin()
	result["pairing_code"] = pair.Code
	result["pairing_expires_at"] = pair.ExpiresAt
	result["pairing_refresh"] = cfg.PairingRefresh
	result["pairing_mode"] = cfg.PairingMode
	// Non-secret presence flag so the UI can tell custom code is configured
	// without device.info ever echoing the credential itself (D36).
	result["pairing_custom_code_set"] = cfg.PairingCustomCode != ""
	return result, nil
}
