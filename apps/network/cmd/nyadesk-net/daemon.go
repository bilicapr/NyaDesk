package main

import (
	"context"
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
	"nyadesk/net/internal/pairing"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/session"
	"nyadesk/net/internal/signal"
)

type daemon struct {
	ctx                context.Context
	dir, name          string
	id                 *device.Identity
	log                *slog.Logger
	sessions           atomic.Pointer[session.Manager]
	endpoint           atomic.Pointer[ipc.Server]
	signalDone         chan struct{}
	reload             chan struct{}
	pairingMaintenance *pairing.Maintenance
	enableSignal       bool
	p2pPort            int

	// uiSeen records that a desktop UI attached at least once. A daemon that
	// was started on its own (CLI use) must stay up, so the exit-on-idle rule
	// only applies after the UI has actually driven this process.
	uiSeen atomic.Bool
	// cancel stops the run loop; set by main so the daemon can retire itself
	// when its UI disappears without a clean stop (crash or forced kill).
	cancel context.CancelFunc
	// uiExitDelay is the grace period for a restarting UI to attach again.
	uiExitDelay time.Duration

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
		signalDone: make(chan struct{}), reload: make(chan struct{}, 1), pairingMaintenance: pairing.NewMaintenance(),
		pins: pins, uiExitDelay: 2 * time.Second,
	}, nil
}

func (a *daemon) Event(role, name string, data any) {
	if s := a.endpoint.Load(); s != nil {
		s.Event(role, name, data)
	}
}

func (a *daemon) IncomingSessionEnded() {
	a.pairingMaintenance.Notify(pairing.SessionEnded)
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

func (a *daemon) Connected(role string) {
	if role == ipc.UI {
		a.uiSeen.Store(true)
	}
}

func (a *daemon) Disconnected(role string) {
	if s := a.sessions.Load(); s != nil {
		s.Disconnected(role)
	}
	if role == ipc.UI && a.uiSeen.Load() {
		go a.exitWhenUIAbsent()
	}
}

// exitWhenUIAbsent retires a desktop-started daemon when its UI vanished
// without stopping it (crash, forced kill or a sign-out race). The delay lets
// a restarting UI attach again, and a CLI-started daemon never arms this path.
func (a *daemon) exitWhenUIAbsent() {
	delay := a.uiExitDelay
	if delay <= 0 {
		delay = 2 * time.Second
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-timer.C:
	case <-a.ctx.Done():
		return
	}
	if endpoint := a.endpoint.Load(); endpoint != nil && endpoint.HasRole(ipc.UI) {
		return
	}
	if a.cancel != nil {
		a.log.Info("desktop UI disconnected; stopping daemon")
		a.cancel()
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
				a.log.Info("local network interfaces changed; rebinding UDP sockets and refreshing STUN")
				a.rebindNetwork()
			}
		}
	}
}

// rebindNetwork recreates the UDP/QUIC path after a local network change so new
// sessions bind to the current interfaces, including a fresh IPv6 socket.
// Without this, prefer_physical_udp sockets stay pinned to the old adapter and
// direct connections silently degrade to the relay. Running sessions keep
// their original path until they end.
func (a *daemon) rebindNetwork() {
	a.mu.Lock()
	sm := a.sessions.Load()
	stunServers := append([]string(nil), a.cfg.STUN...)
	preferPhysical := a.cfg.PreferPhysicalUDP
	client := a.client
	a.mu.Unlock()
	if sm != nil {
		sockets, transport, err := a.openP2P(a.p2pPort, preferPhysical)
		if err != nil && a.p2pPort != 0 {
			// The retired path still owns the configured port while sessions
			// drain; advertise fresh ephemeral sockets instead of failing.
			a.log.Warn("could not reuse configured UDP port after network change",
				"port", a.p2pPort, "error", err)
			sockets, transport, err = a.openP2P(0, preferPhysical)
		}
		if err != nil {
			a.log.Warn("could not rebind UDP sockets after network change", "error", err)
		} else if !sm.ReplaceNetwork(sockets, transport) {
			transport.Close()
			sockets.Close()
		} else {
			a.log.Info("p2p udp sockets rebound after network change",
				"prefer_physical_udp", preferPhysical, "ipv4", sockets.IPv4 != nil, "ipv6", sockets.IPv6 != nil)
		}
		sm.RefreshSTUN(stunServers)
	}
	if client != nil {
		client.ReconnectNow()
	}
	a.Event("", "network.changed", map[string]any{"ok": true})
}
