package main

import (
	"context"
	"encoding/json"
	"runtime"
	"strconv"
	"strings"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/session"
)

const sessionStarting = "session manager is starting"

// resolvePairingCode picks the secret that authorises an outgoing session.
// A frontend with a single secret field may place a six-character pairing code
// in the password slot; promoting it keeps "the code is the consent" working
// instead of falling through to the host's manual approval prompt.
func resolvePairingCode(password, pairingCode string) string {
	code := strings.TrimSpace(pairingCode)
	if code != "" {
		return code
	}
	trimmed := strings.TrimSpace(password)
	if config.ValidPairingCode(trimmed) {
		return trimmed
	}
	return ""
}

type sessionConnectParams struct {
	DeviceID    string   `json:"device_id"`
	Password    string   `json:"password"`
	Mode        string   `json:"mode"`
	PairingCode string   `json:"pairing_code"`
	VideoCodecs []string `json:"video_codecs"`
}

type sessionRef struct {
	SessionID string `json:"session_id"`
}

type sessionAcceptParams struct {
	sessionRef
	Allow json.RawMessage `json:"allow"`
}

type sessionRejectParams struct {
	sessionRef
	Reason string `json:"reason"`
}

type sessionControlParams struct {
	sessionRef
	Action string `json:"action"`
}

// Session IDs use the manager's canonical nonzero uint64 string form.
func validSessionID(id string) bool {
	n, err := strconv.ParseUint(id, 10, 64)
	return err == nil && n != 0 && strconv.FormatUint(n, 10) == id
}

func (a *daemon) rpcConnectSession(_ context.Context, _ string, req ipc.Request) (any, *ipc.Fault) {
	var p sessionConnectParams
	if !decodeRPCObject(req.Params, &p) || (p.Mode != "view" && p.Mode != "control") ||
		!device.ValidID(p.DeviceID) || p.DeviceID == a.id.ID || len(p.Password) > 1024 || len(p.PairingCode) > 64 {
		return rpcFailure("SIGNAL_REJECTED", "invalid peer, password length or mode")
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	client, cfg := a.client, a.cfg
	if client == nil || !client.Connected() {
		return rpcFailure("DEVICE_OFFLINE", "signaling is disconnected")
	}
	sm := a.sessions.Load()
	if sm == nil {
		return rpcFailure("SIGNAL_REJECTED", sessionStarting)
	}
	// A frontend that only owns one secret field sends the six-character code as
	// the password. Treating it as the pairing code lets a correct code authorise
	// the session on its own, instead of leaving the host to prompt for an
	// approval the code already answered.
	pairingCode := resolvePairingCode(p.Password, p.PairingCode)
	id, err := sm.Start(client, p.DeviceID, a.pins[cfg.ServerURL][p.DeviceID], p.Password, p.Mode, pairingCode, a.name, friendlyPlatform(), cfg.STUN, session.StartOption{
		RequestID:    req.ID,
		RelayEnabled: cfg.RelayEnabled(),
		RelayURL:     cfg.EffectiveRelayURL(),
		VideoCodecs:  p.VideoCodecs,
	})
	if err != nil {
		return rpcFailure("SIGNAL_REJECTED", err.Error())
	}
	return map[string]string{"session_id": id}, nil
}

func (a *daemon) rpcAcceptSession(_ context.Context, role string, req ipc.Request) (any, *ipc.Fault) {
	var p sessionAcceptParams
	var allow quicx.Permission
	if !decodeRPCObject(req.Params, &p) || !validSessionID(p.SessionID) || !decodeRPCObject(p.Allow, &allow) || !allow.View {
		return rpcFailure("SIGNAL_REJECTED", "expected a session_id and view permission")
	}
	sm := a.sessions.Load()
	if sm == nil {
		return rpcFailure("SIGNAL_REJECTED", sessionStarting)
	}
	var err error
	if role == ipc.UI {
		err = sm.Approve(p.SessionID, allow)
	} else {
		err = sm.Accept(p.SessionID, allow)
	}
	if err != nil {
		return rpcFailure("SIGNAL_REJECTED", err.Error())
	}
	return struct{}{}, nil
}

func (a *daemon) rpcRejectSession(_ context.Context, _ string, req ipc.Request) (any, *ipc.Fault) {
	var p sessionRejectParams
	if !decodeRPCObject(req.Params, &p) || !validSessionID(p.SessionID) || len(p.Reason) > 512 {
		return rpcFailure("SIGNAL_REJECTED", "invalid session parameters")
	}
	sm := a.sessions.Load()
	if sm == nil {
		return rpcFailure("SIGNAL_REJECTED", sessionStarting)
	}
	if p.Reason == "" {
		p.Reason = "local host rejected the session"
	}
	if err := sm.Reject(p.SessionID, p.Reason); err != nil {
		return rpcFailure("SIGNAL_REJECTED", err.Error())
	}
	return struct{}{}, nil
}

func (a *daemon) rpcCloseSession(_ context.Context, role string, req ipc.Request) (any, *ipc.Fault) {
	var p sessionRef
	if !decodeRPCObject(req.Params, &p) || !validSessionID(p.SessionID) {
		return rpcFailure("SIGNAL_REJECTED", "invalid session parameters")
	}
	sm := a.sessions.Load()
	if sm == nil {
		return rpcFailure("SIGNAL_REJECTED", sessionStarting)
	}
	// Ownership is enforced atomically by the manager. A session owned by
	// another role is indistinguishable from an unknown session to the caller.
	if err := sm.CloseSession(role, p.SessionID); err != nil {
		return rpcFailure("SIGNAL_REJECTED", err.Error())
	}
	return struct{}{}, nil
}

// Only the local UI can use this explicit operation to stop its own
// machine's sharing. The role-scoped session.close RPC remains unchanged.
func (a *daemon) rpcStopSharing(_ context.Context, _ string, req ipc.Request) (any, *ipc.Fault) {
	var p sessionRef
	if !decodeRPCObject(req.Params, &p) || !validSessionID(p.SessionID) {
		return rpcFailure("SIGNAL_REJECTED", "invalid session parameters")
	}
	sm := a.sessions.Load()
	if sm == nil {
		return rpcFailure("SIGNAL_REJECTED", sessionStarting)
	}
	if err := sm.CloseSession(ipc.Host, p.SessionID); err != nil {
		return rpcFailure("SIGNAL_REJECTED", err.Error())
	}
	return struct{}{}, nil
}

func (a *daemon) rpcSessionControl(_ context.Context, role string, req ipc.Request) (any, *ipc.Fault) {
	var p sessionControlParams
	if !decodeRPCObject(req.Params, &p) || !validSessionID(p.SessionID) || strings.TrimSpace(p.Action) == "" {
		return rpcFailure("SIGNAL_REJECTED", "expected a session_id and control action")
	}
	sm := a.sessions.Load()
	if sm == nil {
		return rpcFailure("SIGNAL_REJECTED", sessionStarting)
	}
	// SendControl selects the connected link for this owner. Forward the
	// original object: action-specific fields belong to the session endpoints.
	if err := sm.SendControl(role, p.SessionID, req.Params); err != nil {
		return rpcFailure("SIGNAL_REJECTED", err.Error())
	}
	return struct{}{}, nil
}

func friendlyPlatform() string {
	switch runtime.GOOS {
	case "windows":
		return "Windows"
	case "darwin":
		return "macOS"
	case "linux":
		return "Linux"
	default:
		return runtime.GOOS
	}
}
