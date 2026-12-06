package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/session"
	"nyadesk/net/internal/signal"
)

type daemon struct {
	ctx          context.Context
	dir, name    string
	id           *device.Identity
	log          *slog.Logger
	sessions     *session.Manager
	endpoint     atomic.Pointer[ipc.Server]
	signalDone   chan struct{}
	reload       chan struct{}
	enableSignal bool

	mu     sync.Mutex
	cfg    config.Settings
	client *signal.Client
	pins   map[string]map[string]string // signaling origin -> device ID -> raw public key fingerprint
}

func newDaemon(ctx context.Context, dir, name string, cfg config.Settings, id *device.Identity, log *slog.Logger, enabled bool) (*daemon, error) {
	a := &daemon{ctx: ctx, dir: dir, name: name, cfg: cfg, id: id, log: log, enableSignal: enabled,
		signalDone: make(chan struct{}), reload: make(chan struct{}, 1), pins: make(map[string]map[string]string),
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
}

func (a *daemon) Broadcast(role string, kind byte, data []byte) {
	if s := a.endpoint.Load(); s != nil {
		s.Broadcast(role, kind, data)
	}
}

func (a *daemon) Frame(role string, kind byte, data []byte) { a.sessions.Frame(role, kind, data) }
func (a *daemon) Disconnected(role string)                  { a.sessions.Disconnected(role) }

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
				if online {
					a.log.Info("signaling ready", "device_id", a.id.ID)
				} else {
					a.log.Warn("signaling disconnected", "error", err)
				}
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

func (a *daemon) onSignal(client *signal.Client, server string, msg signal.Message) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.cfg.ServerURL != server || a.client != client {
		return
	}
	switch msg.Type {
	case "signal":
		if msg.Payload != nil {
			a.sessions.Signal(client, msg.From, *msg.Payload, a.pins[server][msg.From], a.cfg.STUN,
				session.Policy{AutoAccept: a.cfg.AutoAccept, AllowControl: a.cfg.AllowControl,
					FPS: a.cfg.FPS, BitrateKbps: a.cfg.BitrateKbps, Resolution: a.cfg.Resolution, Codec: a.cfg.Codec})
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
			a.sessions.Offline(msg.DeviceID)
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
		Resolution   *string   `json:"resolution"`
		Codec        *string   `json:"codec"`
		AllowInsecureHTTP *bool `json:"allow_insecure_http"`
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
	client, cfg := a.client, a.cfg
	a.mu.Unlock()
	f := func(code string, err error) (any, *ipc.Fault) {
		return nil, &ipc.Fault{Code: code, Message: err.Error()}
	}
	fail := func(code, message string) (any, *ipc.Fault) { return f(code, errors.New(message)) }
	success := struct{}{}
	switch req.Method {
	case "hello", "device.info":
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
			ID       string `json:"device_id"`
			Password string `json:"password"`
			Mode     string `json:"mode"`
		}
		if json.Unmarshal(req.Params, &p) != nil || (p.Mode != "view" && p.Mode != "control") || !device.ValidID(p.ID) || p.ID == a.id.ID || len(p.Password) > 1024 {
			return fail("SIGNAL_REJECTED", "invalid peer, password length or mode")
		}
		a.mu.Lock()
		defer a.mu.Unlock()
		if a.client != client {
			return fail("SIGNAL_REJECTED", "signaling server is changing")
		}
		id, err := a.sessions.Start(client, p.ID, a.pins[cfg.ServerURL][p.ID], p.Password, p.Mode, cfg.STUN)
		if err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		return map[string]string{"session_id": id}, nil
	case "session.accept", "session.reject", "session.close":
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
			if role != ipc.Host {
				return fail("PERMISSION_DENIED", "session.accept requires host role")
			}
			err = a.sessions.Accept(p.ID, p.Allow)
		case "session.reject":
			if role != ipc.Host {
				return fail("PERMISSION_DENIED", "session.reject requires host role")
			}
			if p.Reason == "" {
				p.Reason = "local host rejected the session"
			}
			err = a.sessions.Reject(p.ID, p.Reason)
		default:
			err = a.sessions.CloseSession(role, p.ID)
		}
		if err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		return success, nil
	default:
		return fail("NOT_SUPPORTED", "unknown IPC method")
	}
}
