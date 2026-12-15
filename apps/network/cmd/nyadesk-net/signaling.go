package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/pairing"
	"nyadesk/net/internal/session"
	"nyadesk/net/internal/signal"
)

func (a *daemon) signaling() {
	defer close(a.signalDone)
	if !a.enableSignal {
		return
	}
	for a.ctx.Err() == nil {
		a.mu.Lock()
		server := a.cfg.ServerURL
		relayToken := a.cfg.RelayToken
		client := signal.New(server, a.id, a.log)
		// The relay credential never widens to the signaling origin; DialRelay only
		// uses it for relays on another origin.
		client.SetRelayToken(relayToken)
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
					a.pairingMaintenance.Notify(pairing.Check)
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

func (a *daemon) onSignal(client *signal.Client, server string, msg signal.Message) {
	a.mu.Lock()
	if a.cfg.ServerURL != server || a.client != client {
		a.mu.Unlock()
		return
	}
	knownPin := a.pins[server][msg.From]
	cfg := a.cfg
	now := time.Now()
	primary := signal.Pairing{Code: a.pairingCode, ExpiresAt: a.pairingExpires}
	custom := a.customPairing
	a.mu.Unlock()
	switch msg.Type {
	case "signal":
		if msg.Payload != nil {
			if sm := a.sessions.Load(); sm != nil {
				uiOnline, hostOnline := false, false
				if ep := a.endpoint.Load(); ep != nil {
					uiOnline = ep.HasRole(ipc.UI)
					hostOnline = ep.HasRole(ipc.Host)
				}
				sm.Signal(client, msg.From, *msg.Payload, knownPin, cfg.STUN,
					session.Policy{
						AutoAccept:              cfg.AutoAccept,
						AllowControl:            cfg.AllowControl,
						FPS:                     cfg.FPS,
						BitrateKbps:             cfg.BitrateKbps,
						Resolution:              cfg.Resolution,
						Codec:                   cfg.Codec,
						ActivePairingCode:       primary.CodeAt(now),
						ActiveCustomPairingCode: custom.CodeAt(now),
						UIOnline:                uiOnline,
						HostUnavailable:         !hostOnline,
						RequireDesktopAuth:      runtime.GOOS == "darwin" || runtime.GOOS == "linux",
						DisallowIncoming:        !cfg.ConnectionsAllowed(),
						RelayEnabled:            cfg.RelayEnabled(),
						RelayURL:                cfg.EffectiveRelayURL(),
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

func loadPeerPins(dir string) (map[string]map[string]string, error) {
	var pins map[string]map[string]string
	b, err := os.ReadFile(filepath.Join(dir, "peers.json"))
	if err == nil {
		err = json.Unmarshal(b, &pins)
	} else if errors.Is(err, os.ErrNotExist) {
		err = nil
	}
	if pins == nil {
		pins = make(map[string]map[string]string)
	}
	return pins, err
}

func (a *daemon) savePeer(client *signal.Client, server string, p signal.Peer) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.client != client || a.cfg.ServerURL != server {
		return errPairingServerChanged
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
