package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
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
	ctx           context.Context
	dir, name     string
	id            *device.Identity
	log           *slog.Logger
	sessions      atomic.Pointer[session.Manager]
	endpoint      atomic.Pointer[ipc.Server]
	signalDone    chan struct{}
	reload        chan struct{}
	rotatePairing chan struct{}
	enableSignal  bool
	p2pPort       int

	mu             sync.Mutex
	cfg            config.Settings
	client         *signal.Client
	pins           map[string]map[string]string // signaling origin -> device ID -> raw public key fingerprint
	pairingCode    string
	pairingExpires int64
	// customRegistered is the custom code currently published to the signal
	// server; only pairingLoop touches it.
	customRegistered string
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
		if !forced && curExp > 0 && time.Until(time.UnixMilli(curExp)) > 45*time.Second {
			scheduleBeforeExpiry(curExp)
			continue
		}
		refresh, mode, custom := pairingPolicy(cfg)
		// In "both" mode the custom code is published alongside the temporary
		// one; it only has to be registered once per value.
		if mode == "both" && custom != "" && a.customRegistered != custom {
			regCtx, cancelReg := context.WithTimeout(a.ctx, 8*time.Second)
			_, regErr := client.CreatePairingOpts(regCtx, signal.PairingRequest{
				TTLMs: pairingTTL("24h").Milliseconds(), Code: custom,
			})
			cancelReg()
			if regErr != nil {
				a.log.Warn("custom pairing code registration failed", "error", regErr)
			} else {
				a.customRegistered = custom
			}
		}
		ttl := pairingTTL(refresh)
		req := signal.PairingRequest{TTLMs: ttl.Milliseconds()}
		switch {
		case mode == "custom":
			req.Code = custom
		case forced:
			// Mint a fresh temporary code for the refresh button or session end.
		case refresh == "after_session" || refresh == "off":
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
func (a *daemon) watchNetwork() {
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
				a.mu.Lock()
				if sm := a.sessions.Load(); sm != nil {
					sm.RefreshSTUN(a.cfg.STUN)
				}
				client := a.client
				a.mu.Unlock()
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
		client := signal.New(server, a.id, a.log)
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

func (a *daemon) openP2P(port int, preferPhysical bool) (punch.Sockets, *quicx.Transport, error) {
	sockets, err := punch.OpenWithOptions(port, punch.OpenOptions{PreferPhysicalUDP: preferPhysical}, a.log)
	if err != nil {
		return punch.Sockets{}, nil, fmt.Errorf("open UDP sockets: %w", err)
	}
	transport, err := quicx.New(a.ctx, sockets, a.id, a.log)
	if err != nil {
		sockets.Close()
		return punch.Sockets{}, nil, fmt.Errorf("start QUIC listeners: %w", err)
	}
	return sockets, transport, nil
}

func (a *daemon) update(params json.RawMessage) error {
	var p struct {
		Server            *string   `json:"server_url"`
		STUN              *[]string `json:"stun"`
		AutoAccept        *bool     `json:"auto_accept"`
		AllowControl      *bool     `json:"allow_control"`
		FPS               *int      `json:"fps"`
		BitrateKbps       *int      `json:"bitrate_kbps"`
		Resolution        *string   `json:"resolution"`
		Codec             *string   `json:"codec"`
		AllowInsecureHTTP *bool     `json:"allow_insecure_http"`
		PreferPhysicalUDP *bool     `json:"prefer_physical_udp"`
		EnableRelay       *bool     `json:"enable_relay"`
		RelayURL          *string   `json:"relay_url"`
		PairingRefresh    *string   `json:"pairing_refresh"`
		PairingMode       *string   `json:"pairing_mode"`
		PairingCustomCode *string   `json:"pairing_custom_code"`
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
	if p.PairingRefresh != nil {
		next.PairingRefresh = *p.PairingRefresh
	}
	if p.PairingMode != nil {
		next.PairingMode = *p.PairingMode
	}
	if p.PairingCustomCode != nil {
		next.PairingCustomCode = strings.TrimSpace(*p.PairingCustomCode)
	}
	if err := next.Validate(); err != nil {
		return err
	}
	routeChanged := next.PreferPhysicalUDP != a.cfg.PreferPhysicalUDP
	stunChanged := !slices.Equal(next.STUN, a.cfg.STUN)
	sm := a.sessions.Load()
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
			return err
		}
		defer func() {
			if transport != nil {
				transport.Close()
				sockets.Close()
			}
		}()
	}
	if err := next.Save(a.dir); err != nil {
		return err
	}
	if transport != nil {
		if !sm.ReplaceNetwork(sockets, transport) {
			return errors.New("session manager is shutting down")
		}
		transport = nil // transferred to the session manager
		a.log.Info("p2p udp routing updated for new sessions", "prefer_physical_udp", next.PreferPhysicalUDP)
	}
	if sm != nil && (routeChanged || stunChanged) {
		sm.RefreshSTUN(next.STUN)
	}
	changed := next.ServerURL != a.cfg.ServerURL
	// Switching flavour or cadence should show up at once instead of at the
	// next scheduled rotation.
	pairingChanged := next.PairingRefresh != a.cfg.PairingRefresh ||
		next.PairingMode != a.cfg.PairingMode ||
		next.PairingCustomCode != a.cfg.PairingCustomCode
	a.cfg = next
	if changed {
		a.client = nil
		select {
		case a.reload <- struct{}{}:
		default:
		}
	}
	if pairingChanged {
		a.triggerPairingRotate()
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
			result["prefer_physical_udp"] = cfg.PreferPhysicalUDP
			result["enable_relay"] = cfg.RelayEnabled()
			result["relay_url"] = cfg.RelayURL
			result["pairing_code"] = pairCode
			result["pairing_expires_at"] = pairExp
			result["pairing_refresh"] = cfg.PairingRefresh
			result["pairing_mode"] = cfg.PairingMode
			result["pairing_custom_code"] = cfg.PairingCustomCode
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
		refresh, mode, custom := pairingPolicy(cfg)
		req := signal.PairingRequest{TTLMs: pairingTTL(refresh).Milliseconds()}
		if mode == "custom" {
			req.Code = custom
		}
		result, err := client.CreatePairingOpts(ctx, req)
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
		cfg = a.cfg
		sm := a.sessions.Load()
		if sm == nil {
			return fail("SIGNAL_REJECTED", "session manager is starting")
		}
		id, err := sm.Start(client, p.ID, a.pins[cfg.ServerURL][p.ID], p.Password, p.Mode, p.PairingCode, a.name, friendlyPlatform(), cfg.STUN, session.StartOption{
			RequestID:    req.ID,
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
