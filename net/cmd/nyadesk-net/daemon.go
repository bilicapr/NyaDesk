package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net"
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

	// mu guards the current settings, signaling client, peer pins and pairing state.
	mu              sync.Mutex
	cfg             config.Settings
	client          *signal.Client
	pins            map[string]map[string]string // signaling origin -> device ID -> raw public key fingerprint
	pairingCode     string
	pairingExpires  int64
	customPairing   signal.Pairing
	pairingRevision uint64
}

func newDaemon(ctx context.Context, dir, name string, cfg config.Settings, id *device.Identity, log *slog.Logger, enabled bool) (*daemon, error) {
	pins, err := loadPeerPins(dir)
	if err != nil {
		return nil, err
	}
	return &daemon{
		ctx: ctx, dir: dir, name: name, cfg: cfg, id: id, log: log, enableSignal: enabled,
		signalDone: make(chan struct{}), reload: make(chan struct{}, 1), rotatePairing: make(chan struct{}, 1),
		pins: pins,
	}, nil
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
