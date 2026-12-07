package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"math/rand/v2"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/session"
	"nyadesk/net/internal/signal"
)

type daemon struct {
	ctx          context.Context
	dir, name    string
	id           *device.Identity
	log          *slog.Logger
	sessions     atomic.Pointer[session.Manager]
	endpoint      atomic.Pointer[ipc.Server]
	signalDone    chan struct{}
	reload        chan struct{}
	rotatePairing chan struct{}
	enableSignal  bool

	mu             sync.Mutex
	cfg            config.Settings
	client         *signal.Client
	pins           map[string]map[string]string // signaling origin -> device ID -> raw public key fingerprint
	pairingCode    string
	pairingExpires int64
}

func newDaemon(ctx context.Context, dir, name string, cfg config.Settings, id *device.Identity, log *slog.Logger, enabled bool) (*daemon, error) {
	a := &daemon{ctx: ctx, dir: dir, name: name, cfg: cfg, id: id, log: log, enableSignal: enabled,
		signalDone: make(chan struct{}), reload: make(chan struct{}, 1), rotatePairing: make(chan struct{}, 1),
		pins: make(map[string]map[string]string),
	}
	b, err := os.ReadFile(filepath.Join(dir, "peers.json"))
	if err == nil {
		err = json.Unmarshal(b, &a.pins)
	}
	if errors.Is(err, os.ErrNotExist) {
		err = nil
	}
	if a.pins == nil {
		a.pins = make(map[string]map[string]string)
	}
	return a, err
}

func (a *daemon) Event(role, name string, data any) {
	if s := a.endpoint.Load(); s != nil {
		s.Event(role, name, data)
	}
	// Automatically rotate the pairing code once an incoming remote-control session ends.
	if role == ipc.Host && name == "session.state" {
		if b, err := json.Marshal(data); err == nil {
			var st struct {
				State string `json:"state"`
			}
			if json.Unmarshal(b, &st) == nil && (st.State == "closed" || st.State == "failed") {
				a.triggerPairingRotate()
			}
		}
	}
}

func (a *daemon) triggerPairingRotate() {
	select {
	case a.rotatePairing <- struct{}{}:
	default:
	}
}

// pairingLoop keeps an active pairing code ready on demand (when UI or auto-accept
// host is attached), rotates it after a remote-control session ends, and applies
// exponential backoff with jitter on errors/RATE_LIMITED to prevent retry storms.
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
		curExp := a.pairingExpires
		autoAccept := a.cfg.AutoAccept
		a.mu.Unlock()
		if client == nil || !client.Connected() {
			continue
		}
		// Only auto-renew when a local UI or auto-accept Host actually needs a live code.
		ep := a.endpoint.Load()
		needCode := ep != nil && (ep.HasRole(ipc.UI) || (ep.HasRole(ipc.Host) && autoAccept))
		if !forced && !needCode {
			resetRenew(60 * time.Second)
			continue
		}
		if !forced && curExp > 0 && time.Until(time.UnixMilli(curExp)) > 45*time.Second {
			scheduleBeforeExpiry(curExp)
			continue
		}
		reqCtx, cancel := context.WithTimeout(a.ctx, 8*time.Second)
		res, err := client.CreatePairing(reqCtx)
		cancel()
		if err != nil {
			failures++
			baseWait := 5 * time.Second
			if signal.ErrorCode(err) == "RATE_LIMITED" {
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
		a.mu.Lock()
		a.pairingCode = res.Code
		a.pairingExpires = res.ExpiresAt
		a.mu.Unlock()
		scheduleBeforeExpiry(res.ExpiresAt)
		a.Event(ipc.UI, "pairing.updated", map[string]any{
			"code":       res.Code,
			"expires_at": res.ExpiresAt,
		})
	}
}

func (a *daemon) Broadcast(role string, kind byte, data []byte) {
	if s := a.endpoint.Load(); s != nil {
		s.Broadcast(role, kind, data)
	}
}

func (a *daemon) BroadcastCoalesced(role string, kind byte, data []byte) {
	if s := a.endpoint.Load(); s != nil {
		s.BroadcastCoalesced(role, kind, data)
	}
}

func (a *daemon) VideoDropped(role string, data []byte) {
	if s := a.sessions.Load(); s != nil {
		s.VideoDropped(role, data)
	}
}

// watchNetwork periodically snapshots local interface IPs so a Wi-Fi/Ethernet/VPN
// switch immediately invalidates stale STUN mappings and kicks signaling reconnect.
func (a *daemon) watchNetwork(sockets punch.Sockets) {
	snapshot := func() string {
		addrs, err := net.InterfaceAddrs()
		if err != nil {
			return ""
		}
		out := make([]string, 0, len(addrs))
		for _, addr := range addrs {
			s := addr.String()
			if strings.HasPrefix(s, "127.") || strings.HasPrefix(s, "::1/") || strings.HasPrefix(s, "fe80:") {
				continue
			}
			out = append(out, s)
		}
		slices.Sort(out)
		return strings.Join(out, ",")
	}
	prev := snapshot()
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-a.ctx.Done():
			return
		case <-ticker.C:
			cur := snapshot()
			if cur != "" && cur != prev {
				prev = cur
				a.log.Info("local network interfaces changed; refreshing STUN and signaling")
				sockets.InvalidateSTUNCache()
				a.mu.Lock()
				stunServers := a.cfg.STUN
				client := a.client
				a.mu.Unlock()
				sockets.WarmSTUN(a.ctx, stunServers)
				if client != nil {
					client.ReconnectNow()
				}
				a.Event("", "network.changed", map[string]any{"ok": true})
			}
		}
	}
}

func (a *daemon) Frame(role string, kind byte, data []byte) {
	if s := a.sessions.Load(); s != nil {
		s.Frame(role, kind, data)
	}
}
func (a *daemon) Disconnected(role string) {
	if s := a.sessions.Load(); s != nil {
		s.Disconnected(role)
	}
}

func (a *daemon) signaling() {
	defer close(a.signalDone)
	if !a.enableSignal {
		return
	}
	for a.ctx.Err() == nil {
		a.mu.Lock()
		server := a.cfg.ServerURL
		client := signal.New(server, a.id)
		a.client = client
		a.mu.Unlock()
		ctx, cancel := context.WithCancel(a.ctx)
		done := make(chan struct{})
		go func() {
			defer close(done)
			client.Run(ctx, a.name, runtime.GOOS, func(msg signal.Message) { a.onSignal(client, server, msg) }, func(online bool, err error) {
				errText := ""
				if online {
					a.log.Info("signaling ready", "device_id", a.id.ID)
					a.triggerPairingRotate()
				} else {
					if err != nil {
						errText = err.Error()
					}
					a.log.Warn("signaling disconnected", "error", err)
				}
				a.Event("", "device.status", map[string]any{
					"online": online,
					"error":  errText,
				})
			})
		}()
	wait:
		for {
			select {
			case <-a.ctx.Done():
				break wait
			case <-a.reload:
				a.mu.Lock()
				changed := a.client != client
				a.mu.Unlock()
				if changed {
					break wait
				}
			}
		}
		cancel()
		<-done
	}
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

func (a *daemon) onSignal(client *signal.Client, server string, msg signal.Message) {
	a.mu.Lock()
	if a.cfg.ServerURL != server || a.client != client {
		a.mu.Unlock()
		return
	}
	knownPin := a.pins[server][msg.From]
	cfg := a.cfg
	pairCode := a.pairingCode
	a.mu.Unlock()
	switch msg.Type {
	case "signal":
		if msg.Payload != nil {
			if sm := a.sessions.Load(); sm != nil {
				uiOnline := false
				if ep := a.endpoint.Load(); ep != nil {
					uiOnline = ep.HasRole(ipc.UI)
				}
				sm.Signal(client, msg.From, *msg.Payload, knownPin, cfg.STUN,
					session.Policy{
						AutoAccept:        cfg.AutoAccept,
						AllowControl:      cfg.AllowControl,
						FPS:               cfg.FPS,
						BitrateKbps:       cfg.BitrateKbps,
						Resolution:        cfg.Resolution,
						Codec:             cfg.Codec,
						ActivePairingCode: pairCode,
						UIOnline:          uiOnline,
						RelayEnabled:      cfg.RelayEnabled(),
						RelayURL:          cfg.EffectiveRelayURL(),
					})
			}
		}
	case "peer_online":
		if msg.Online == nil || !device.ValidID(msg.DeviceID) {
			return
		}
		a.Event("", "device.online", struct {
			DeviceID string `json:"device_id"`
			Online   bool   `json:"online"`
		}{msg.DeviceID, *msg.Online})
		if !*msg.Online {
			if sm := a.sessions.Load(); sm != nil {
				sm.Offline(msg.DeviceID)
			}
		}
	case "error":
		a.Event("", "error", &ipc.Fault{Code: msg.Code, Message: msg.Message})
	}
}

func (a *daemon) savePeer(server string, p signal.Peer) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.cfg.ServerURL != server {
		return errors.New("signaling server changed during pairing")
	}
	if a.pins[server] == nil {
		a.pins[server] = make(map[string]string)
	}
	old := a.pins[server][p.DeviceID]
	a.pins[server][p.DeviceID] = p.Fingerprint
	if err := config.WriteJSON(filepath.Join(a.dir, "peers.json"), a.pins); err != nil {
		if old == "" {
			delete(a.pins[server], p.DeviceID)
		} else {
			a.pins[server][p.DeviceID] = old
		}
		return err
	}
	return nil
}

func (a *daemon) update(params json.RawMessage) error {
	var p struct {
		Server       *string   `json:"server_url"`
		STUN         *[]string `json:"stun"`
		AutoAccept   *bool     `json:"auto_accept"`
		AllowControl *bool     `json:"allow_control"`
		FPS          *int      `json:"fps"`
		BitrateKbps  *int      `json:"bitrate_kbps"`
		Resolution        *string   `json:"resolution"`
		Codec             *string   `json:"codec"`
		AllowInsecureHTTP *bool     `json:"allow_insecure_http"`
		EnableRelay       *bool     `json:"enable_relay"`
		RelayURL          *string   `json:"relay_url"`
	}
	if err := json.Unmarshal(params, &p); err != nil {
		return err
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	next := a.cfg
	if p.Server != nil {
		next.ServerURL = strings.TrimRight(*p.Server, "/")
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
	if p.EnableRelay != nil {
		v := *p.EnableRelay
		next.EnableRelay = &v
	}
	if p.RelayURL != nil {
		next.RelayURL = strings.TrimRight(*p.RelayURL, "/")
	}
	if err := next.Save(a.dir); err != nil {
		return err
	}
	changed := next.ServerURL != a.cfg.ServerURL
	a.cfg = next
	if changed {
		a.client = nil
		select {
		case a.reload <- struct{}{}:
		default:
		}
	}
	return nil
}

var pairingCode = regexp.MustCompile(`^[0-9]{6}$`)

func (a *daemon) Call(ctx context.Context, role string, req ipc.Request) (any, *ipc.Fault) {
	a.mu.Lock()
	client, cfg, pairCode, pairExp := a.client, a.cfg, a.pairingCode, a.pairingExpires
	a.mu.Unlock()
	f := func(code string, err error) (any, *ipc.Fault) {
		return nil, &ipc.Fault{Code: code, Message: err.Error()}
	}
	fail := func(code, message string) (any, *ipc.Fault) { return f(code, errors.New(message)) }
	success := struct{}{}
	switch req.Method {
	case "hello", "device.info":
		if req.Method == "hello" && (role == ipc.UI || (role == ipc.Host && cfg.AutoAccept)) && pairCode == "" && client != nil && client.Connected() {
			a.triggerPairingRotate()
		}
		result := map[string]any{"device_id": a.id.ID, "name": a.name, "platform": runtime.GOOS, "version": version, "server_connected": client != nil && client.Connected()}
		if req.Method == "device.info" {
			result["server_url"] = cfg.ServerURL
			result["stun"] = cfg.STUN
			result["auto_accept"] = cfg.AutoAccept
			result["allow_control"] = cfg.AllowControl
			result["fps"] = cfg.FPS
			result["bitrate_kbps"] = cfg.BitrateKbps
			result["resolution"] = cfg.Resolution
			result["codec"] = cfg.Codec
			result["allow_insecure_http"] = cfg.AllowInsecureHTTP
			result["enable_relay"] = cfg.RelayEnabled()
			result["relay_url"] = cfg.RelayURL
			result["pairing_code"] = pairCode
			result["pairing_expires_at"] = pairExp
		}
		return result, nil
	case "settings.update":
		if err := a.update(req.Params); err != nil {
			return f("NOT_SUPPORTED", err)
		}
		return success, nil
	case "pairing.create":
		if client == nil || !client.Connected() {
			return fail("DEVICE_OFFLINE", "signaling is disconnected")
		}
		result, err := client.CreatePairing(ctx)
		if err != nil {
			return f(signal.ErrorCode(err), err)
		}
		a.mu.Lock()
		a.pairingCode = result.Code
		a.pairingExpires = result.ExpiresAt
		a.mu.Unlock()
		return result, nil
	case "pairing.join":
		if client == nil || !client.Connected() {
			return fail("DEVICE_OFFLINE", "signaling is disconnected")
		}
		var p struct {
			Code string `json:"code"`
		}
		if json.Unmarshal(req.Params, &p) != nil || !pairingCode.MatchString(p.Code) {
			return fail("PAIR_CODE_INVALID", "expected a six-digit pairing code")
		}
		peer, err := client.LookupPairing(ctx, p.Code)
		if err != nil {
			return f(signal.ErrorCode(err), err)
		}
		if err := a.savePeer(cfg.ServerURL, peer); err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		return map[string]string{"device_id": peer.DeviceID, "fingerprint": peer.Fingerprint}, nil
	case "session.connect":
		if role != ipc.UI {
			return fail("PERMISSION_DENIED", "session.connect requires ui role")
		}
		if client == nil || !client.Connected() {
			return fail("DEVICE_OFFLINE", "signaling is disconnected")
		}
		var p struct {
			ID          string `json:"device_id"`
			Password    string `json:"password"`
			Mode        string `json:"mode"`
			PairingCode string `json:"pairing_code"`
		}
		if json.Unmarshal(req.Params, &p) != nil || (p.Mode != "view" && p.Mode != "control") || !device.ValidID(p.ID) || p.ID == a.id.ID || len(p.Password) > 1024 || len(p.PairingCode) > 64 {
			return fail("SIGNAL_REJECTED", "invalid peer, password length or mode")
		}
		p.PairingCode = strings.TrimSpace(p.PairingCode)
		a.mu.Lock()
		defer a.mu.Unlock()
		if a.client != client {
			return fail("SIGNAL_REJECTED", "signaling server is changing")
		}
		sm := a.sessions.Load()
		if sm == nil {
			return fail("SIGNAL_REJECTED", "session manager is starting")
		}
		id, err := sm.Start(client, p.ID, a.pins[cfg.ServerURL][p.ID], p.Password, p.Mode, p.PairingCode, a.name, friendlyPlatform(), cfg.STUN, session.StartOption{
			RelayEnabled: cfg.RelayEnabled(),
			RelayURL:     cfg.EffectiveRelayURL(),
		})
		if err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		return map[string]string{"session_id": id}, nil
	case "session.accept", "session.reject", "session.close":
		sm := a.sessions.Load()
		if sm == nil {
			return fail("SIGNAL_REJECTED", "session manager is starting")
		}
		var p struct {
			ID     string           `json:"session_id"`
			Allow  quicx.Permission `json:"allow"`
			Reason string           `json:"reason"`
		}
		if json.Unmarshal(req.Params, &p) != nil || p.ID == "" || len(p.Reason) > 512 {
			return fail("SIGNAL_REJECTED", "invalid session parameters")
		}
		var err error
		switch req.Method {
		case "session.accept":
			if role != ipc.Host && role != ipc.UI {
				return fail("PERMISSION_DENIED", "session.accept requires host or ui role")
			}
			err = sm.Accept(p.ID, p.Allow)
			if err == nil && role == ipc.UI {
				a.Event(ipc.Host, "session.approved", map[string]any{
					"session_id": p.ID,
					"allow":      p.Allow,
				})
			}
		case "session.reject":
			if role != ipc.Host && role != ipc.UI {
				return fail("PERMISSION_DENIED", "session.reject requires host or ui role")
			}
			if p.Reason == "" {
				p.Reason = "local host rejected the session"
			}
			err = sm.Reject(p.ID, p.Reason)
		default:
			err = sm.CloseSession(role, p.ID)
		}
		if err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		return success, nil
	case "session.control":
		sm := a.sessions.Load()
		if sm == nil {
			return fail("SIGNAL_REJECTED", "session manager is starting")
		}
		var p struct {
			ID string `json:"session_id"`
		}
		if json.Unmarshal(req.Params, &p) != nil || p.ID == "" {
			return fail("SIGNAL_REJECTED", "missing session_id for session.control")
		}
		if err := sm.SendControl(role, p.ID, req.Params); err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		return success, nil
	default:
		return fail("NOT_SUPPORTED", "unknown IPC method")
	}
}
