package punch

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/signal"
	"nyadesk/net/internal/stun"
)

const (
	MaxCandidates = 24
	stunCacheTTL  = 60 * time.Second
	probeGrace    = 60 * time.Millisecond
	// maxProbePackets caps one Probe invocation across all targets (and reply
	// datagrams). Without it 24 signaled candidates turn into ~1000 datagrams
	// per round; a peer can list up to MaxCandidates entries in one offer.
	maxProbePackets = 384

	// Signaling can deliver the peer's offer/answer seconds after the other side
	// already started probing. Those probes arrive at a socket that has no
	// watcher yet, so they used to be dropped as "unknown transaction" — the two
	// sides then punched into each other's closed window and both reported a
	// probe timeout even though the path worked. Keep a bounded, short-lived
	// memory of such probes so a probe round that starts late still sees them.
	earlyProbeTTL   = 20 * time.Second
	earlyProbeIDs   = 8
	earlyProbePerID = 6
)

var (
	magic      = [4]byte{0x0e, 0x59, 0, 0}
	ErrEmpty   = errors.New("no compatible local and remote candidates")
	ErrTimeout = errors.New("no peer probes received before the deadline")
)

func ProbePacket(id uint64) [32]byte {
	var p [32]byte
	copy(p[:4], magic[:])
	binary.LittleEndian.PutUint64(p[4:12], id)
	return p
}

func ParseProbe(p []byte) (uint64, bool) {
	if len(p) < 12 || [4]byte(p[:4]) != magic {
		return 0, false
	}
	id := binary.LittleEndian.Uint64(p[4:12])
	return id, id != 0
}

type watchSTUN struct {
	remote  netip.AddrPort
	packets chan []byte
}

type Socket struct {
	Transport    *quic.Transport
	Family       string
	conn         *net.UDPConn
	log          *slog.Logger
	cancel       context.CancelFunc
	done         chan struct{}
	mu           sync.Mutex
	transactions map[[12]byte]watchSTUN
	probes       map[uint64]chan netip.AddrPort
	early        map[uint64]*earlyProbes
	cachedSTUN   netip.AddrPort
	cachedAt     time.Time
	cachedFor    []string
	stunEpoch    uint64
}

// earlyProbes remembers peer probe sources seen before this side started its own
// probe round for that session.
type earlyProbes struct {
	srcs []netip.AddrPort
	at   time.Time
}

// componentLogger namespaces punch diagnostics and falls back to the process
// default logger when a caller did not pass one (tests, ad-hoc tools).
func componentLogger() *slog.Logger { return slog.Default().With("component", "punch") }

func (s *Socket) logger() *slog.Logger {
	if s != nil && s.log != nil {
		return s.log
	}
	return componentLogger()
}

func (s *Socket) stunSnapshot(servers []string) (netip.AddrPort, time.Duration, uint64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if age := time.Since(s.cachedAt); len(servers) > 0 && s.cachedSTUN.IsValid() && age < stunCacheTTL && slices.Equal(s.cachedFor, servers) {
		return s.cachedSTUN, age, s.stunEpoch
	}
	return netip.AddrPort{}, 0, s.stunEpoch
}

func (s *Socket) setCachedSTUN(addr netip.AddrPort, servers []string, epoch uint64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if epoch == s.stunEpoch {
		s.cachedSTUN = addr
		s.cachedAt = time.Now()
		s.cachedFor = slices.Clone(servers)
	}
}

func (s *Socket) invalidateSTUN() {
	s.mu.Lock()
	s.cachedSTUN = netip.AddrPort{}
	s.cachedAt = time.Time{}
	s.cachedFor = nil
	s.stunEpoch++
	s.mu.Unlock()
}

func Listen(family string, port int, logs ...*slog.Logger) (*Socket, error) {
	return listen(family, port, false, logs...)
}

func listen(family string, port int, preferPhysical bool, logs ...*slog.Logger) (*Socket, error) {
	log := componentLogger()
	if len(logs) > 0 && logs[0] != nil {
		log = logs[0].With("component", "punch")
	}
	log = log.With("family", family)
	if family != "ipv4" && family != "ipv6" {
		log.Warn("udp bind rejected", "reason", "unknown address family", "requested_port", port)
		return nil, errors.New("unknown UDP address family")
	}
	network := "udp4"
	if family == "ipv6" {
		network = "udp6"
	}
	conn, err := listenUDP(network, port, preferPhysical, log)
	if err != nil {
		log.Warn("udp bind failed", "network", network, "requested_port", port, "error", err)
		return nil, err
	}
	tuneUDPBuffers(conn, log)
	ctx, cancel := context.WithCancel(context.Background())
	s := &Socket{
		Transport: &quic.Transport{Conn: conn}, Family: family, conn: conn, log: log,
		cancel: cancel, done: make(chan struct{}),
		transactions: make(map[[12]byte]watchSTUN), probes: make(map[uint64]chan netip.AddrPort),
		early: make(map[uint64]*earlyProbes),
	}
	// The first call enables demultiplexing synchronously before any sends.
	ready, stop := context.WithCancel(ctx)
	stop()
	if _, _, err := s.Transport.ReadNonQUICPacket(ready, nil); err != nil && !errors.Is(err, context.Canceled) {
		log.Warn("udp demultiplexer init failed", "network", network, "error", err)
		cancel()
		s.Transport.Close()
		conn.Close()
		return nil, err
	}
	go s.read(ctx)
	log.Info("udp socket bound", "network", network, "requested_port", port,
		"local_addr", conn.LocalAddr().String())
	return s, nil
}

func listenUDP(network string, port int, preferPhysical bool, log *slog.Logger) (*net.UDPConn, error) {
	if preferPhysical {
		conn, name, index, err := listenOnPhysicalInterface(network, port)
		if err == nil {
			log.Info("p2p udp bound to physical interface", "interface", name, "if_index", index,
				"local_addr", conn.LocalAddr().String())
			return conn, nil
		}
		log.Warn("p2p physical interface unavailable; using system routing", "error", err)
	}
	return net.ListenUDP(network, &net.UDPAddr{Port: port})
}

func tuneUDPBuffers(conn *net.UDPConn, log *slog.Logger) {
	if err := conn.SetReadBuffer(4 << 20); err != nil {
		log.Debug("udp read buffer 4MiB unavailable", "error", err, "fallback", "2MiB")
		if err := conn.SetReadBuffer(2 << 20); err != nil {
			log.Warn("udp read buffer tuning failed", "error", err)
		}
	}
	if err := conn.SetWriteBuffer(4 << 20); err != nil {
		log.Debug("udp write buffer 4MiB unavailable", "error", err, "fallback", "2MiB")
		if err := conn.SetWriteBuffer(2 << 20); err != nil {
			log.Warn("udp write buffer tuning failed", "error", err)
		}
	}
}

func (s *Socket) Close() {
	s.logger().Debug("udp socket closing", "local_addr", s.conn.LocalAddr().String())
	s.cancel()
	s.Transport.Close()
	s.conn.Close()
	<-s.done
}

func (s *Socket) WriteTo(p []byte, to net.Addr) (int, error) { return s.Transport.WriteTo(p, to) }

func (s *Socket) WatchSTUN(id [12]byte, from netip.AddrPort) (<-chan []byte, func()) {
	ch := make(chan []byte, 1)
	s.mu.Lock()
	s.transactions[id] = watchSTUN{from, ch}
	s.mu.Unlock()
	return ch, func() { s.mu.Lock(); delete(s.transactions, id); s.mu.Unlock() }
}

func (s *Socket) watchProbe(id uint64, ch chan netip.AddrPort) func() {
	s.mu.Lock()
	s.probes[id] = ch
	early := s.takeEarlyLocked(id)
	s.mu.Unlock()
	for _, from := range early {
		select {
		case ch <- from:
		default:
			s.logger().Debug("early probe replay dropped", "reason", "watcher channel full",
				"from", from.String(), "id", id)
		}
	}
	return func() { s.mu.Lock(); delete(s.probes, id); s.mu.Unlock() }
}

// rememberEarlyLocked records a probe source that arrived while no watcher was
// registered. The caller holds s.mu.
func (s *Socket) rememberEarlyLocked(id uint64, from netip.AddrPort) {
	now := time.Now()
	for key, e := range s.early {
		if now.Sub(e.at) > earlyProbeTTL {
			delete(s.early, key)
		}
	}
	e := s.early[id]
	if e == nil {
		if len(s.early) >= earlyProbeIDs {
			s.pruneOldestEarlyLocked()
		}
		e = &earlyProbes{}
		s.early[id] = e
	}
	e.at = now
	for _, prior := range e.srcs {
		if prior == from {
			return
		}
	}
	if len(e.srcs) >= earlyProbePerID {
		return
	}
	e.srcs = append(e.srcs, from)
}

func (s *Socket) pruneOldestEarlyLocked() {
	var oldestID uint64
	var oldestAt time.Time
	first := true
	for id, e := range s.early {
		if first || e.at.Before(oldestAt) {
			oldestID, oldestAt, first = id, e.at, false
		}
	}
	if !first {
		delete(s.early, oldestID)
	}
}

// takeEarlyLocked hands back the remembered sources for one session and forgets
// them. The caller holds s.mu.
func (s *Socket) takeEarlyLocked(id uint64) []netip.AddrPort {
	e := s.early[id]
	if e == nil {
		return nil
	}
	delete(s.early, id)
	if time.Since(e.at) > earlyProbeTTL {
		return nil
	}
	return e.srcs
}

func (s *Socket) read(ctx context.Context) {
	defer close(s.done)
	log := s.logger()
	var b [2048]byte
	var packets, probes, stunReplies, unknown uint64
	lastSummary := time.Now()
	summary := func() {
		now := time.Now()
		if now.Sub(lastSummary) < time.Second {
			return
		}
		if packets > 0 {
			log.Info("udp rx summary",
				"packets", packets, "probes", probes,
				"stun_replies", stunReplies, "unknown", unknown,
				"interval_ms", now.Sub(lastSummary).Milliseconds())
		}
		packets, probes, stunReplies, unknown = 0, 0, 0, 0
		lastSummary = now
	}
	for {
		n, remote, err := s.Transport.ReadNonQUICPacket(ctx, b[:])
		if err != nil {
			if ctx.Err() == nil {
				log.Warn("udp read loop stopped", "error", err)
			} else {
				log.Debug("udp read loop stopped", "reason", "socket closed")
			}
			return
		}
		a, ok := remote.(*net.UDPAddr)
		if !ok {
			log.Debug("udp packet with unexpected address type", "remote", remote.String(), "bytes", n)
			continue
		}
		from := a.AddrPort()
		from = netip.AddrPortFrom(from.Addr().Unmap(), from.Port())
		p := b[:n]
		unmatchedTx := false
		s.mu.Lock()
		if id, ok := ParseProbe(p); ok {
			packets++
			probes++
			if ch := s.probes[id]; ch != nil {
				select {
				case ch <- from:
				default:
					log.Debug("probe delivery dropped", "reason", "watcher channel full", "from", from.String(), "id", id)
				}
			} else {
				unknown++
				s.rememberEarlyLocked(id, from)
				log.Debug("probe packet buffered for late watcher", "from", from.String(), "bytes", n, "id", id)
			}
		} else if id, ok := stun.Transaction(p); ok {
			packets++
			stunReplies++
			if w, found := s.transactions[id]; found && w.remote == from {
				select {
				case w.packets <- append([]byte(nil), p...):
				default:
					log.Debug("stun reply delivery dropped", "reason", "watcher channel full", "from", from.String(), "bytes", n)
				}
			} else {
				unknown++
				unmatchedTx = true
			}
		} else {
			packets++
			unknown++
			log.Debug("non-probe udp packet received", "from", from.String(), "bytes", n)
		}
		s.mu.Unlock()
		if unmatchedTx {
			log.Debug("stun reply without transaction", "from", from.String(), "bytes", n)
		}
		summary()
	}
}

type Sockets struct {
	IPv4, IPv6 *Socket
	log        *slog.Logger
}

func (s Sockets) logger() *slog.Logger {
	if s.log != nil {
		return s.log
	}
	return componentLogger()
}

// allowLoopbackCandidates keeps 127.0.0.1 / ::1 in the candidate list. Only the
// in-process loopback selftest wants those: advertising them to a real peer can
// never work and only crowds the probe rounds. Read per call so tests can set it
// with t.Setenv.
func allowLoopbackCandidates() bool {
	return os.Getenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES") == "1"
}

// hasRoutableIPv6 reports whether a udp6 socket could produce anything usable:
// a non-loopback, non-link-local IPv6 address exists, either on an interface or
// as the source address the kernel picks for an IPv6 route. Without one a udp6
// socket can only yield candidates the peer cannot reach (fe80:: means nothing
// outside the local link), which used to flood the offer with dead paths and
// stall hole punching.
//
// The route lookup matters on Android, where netlink enumeration is denied and
// the interface table comes back empty even though the device has IPv6.
func hasRoutableIPv6() bool {
	addrs, err := net.InterfaceAddrs()
	if err == nil {
		for _, a := range addrs {
			prefix, perr := netip.ParsePrefix(a.String())
			if perr != nil {
				continue
			}
			ip := prefix.Addr().Unmap()
			if ip.Is6() && ip.IsGlobalUnicast() && !ip.IsLinkLocalUnicast() && !ip.IsLoopback() {
				return true
			}
		}
	}
	for _, prefix := range discoverLocalAddrs() {
		ip := prefix.Addr().Unmap()
		if ip.Is6() && ip.IsGlobalUnicast() && !ip.IsLinkLocalUnicast() && !ip.IsLoopback() {
			return true
		}
	}
	return false
}

// hasBindableIPv6 reports whether binding a udp6 socket is worth it at all.
// Kept separate from hasRoutableIPv6 because the two questions differ — a host
// whose only IPv6 is ULA can still carry probe traffic and STUN replies even
// though its own address is not a path a peer can dial.
func hasBindableIPv6() bool { return hasRoutableIPv6() }

type OpenOptions struct {
	PreferPhysicalUDP bool
}

func Open(port int, logs ...*slog.Logger) (Sockets, error) {
	return OpenWithOptions(port, OpenOptions{}, logs...)
}

func OpenWithOptions(port int, opts OpenOptions, logs ...*slog.Logger) (Sockets, error) {
	log := componentLogger()
	if len(logs) > 0 && logs[0] != nil {
		log = logs[0].With("component", "punch")
	}
	// A configured port applies to both families. Ephemeral ports may differ.
	// Skip the IPv6 socket entirely when the host has no routable IPv6: binding
	// one still succeeds (dual stack) but every candidate it yields is dead.
	var v6 *Socket
	var e6 error
	if hasRoutableIPv6() {
		v6, e6 = listen("ipv6", port, opts.PreferPhysicalUDP, log)
	} else {
		log.Info("udp6 socket skipped", "reason", "no routable ipv6 address", "requested_port", port)
	}
	v4, e4 := listen("ipv4", port, opts.PreferPhysicalUDP, log)
	if v4 == nil && v6 == nil {
		log.Warn("no udp sockets available", "requested_port", port, "ipv4_error", e4, "ipv6_error", e6)
		return Sockets{}, errors.Join(e4, e6)
	}
	sockets := Sockets{IPv4: v4, IPv6: v6, log: log}
	log.Info("udp sockets opened", "requested_port", port, "ipv4", v4 != nil, "ipv6", v6 != nil)
	return sockets, nil
}

func (s Sockets) all() []*Socket {
	var out []*Socket
	if s.IPv6 != nil {
		out = append(out, s.IPv6)
	}
	if s.IPv4 != nil {
		out = append(out, s.IPv4)
	}
	return out
}

func (s Sockets) Close() {
	for _, socket := range s.all() {
		socket.Close()
	}
}

func (s Sockets) For(addr netip.AddrPort) *Socket {
	if addr.Addr().Is4() {
		return s.IPv4
	}
	return s.IPv6
}

// WarmSTUN queries STUN servers concurrently in the background to populate the
// socket mapping cache before the first session starts.
func (s Sockets) WarmSTUN(ctx context.Context, servers []string) {
	if len(servers) == 0 {
		return
	}
	log := s.logger()
	for _, socket := range s.all() {
		_, _, epoch := socket.stunSnapshot(servers)
		go func() {
			start := time.Now()
			qctx, cancel := context.WithTimeout(ctx, 3*time.Second)
			defer cancel()
			family := "ip4"
			if socket.Family == "ipv6" {
				family = "ip6"
			}
			log.Debug("stun warmup started", "family", socket.Family, "servers", len(servers),
				"local_addr", socket.conn.LocalAddr().String())
			if addr, err := stun.QueryAny(qctx, socket, family, servers); err == nil && addr.IsValid() {
				socket.setCachedSTUN(addr, servers, epoch)
				log.Info("stun warmup mapped", "family", socket.Family, "mapped", addr.String(),
					"elapsed_ms", time.Since(start).Milliseconds())
			} else {
				log.Warn("stun warmup failed", "family", socket.Family, "error", err,
					"elapsed_ms", time.Since(start).Milliseconds())
			}
		}()
	}
}

// InvalidateSTUNCache clears cached STUN mappings (e.g. after a local network change).
func (s Sockets) InvalidateSTUNCache() {
	s.logger().Info("stun mapping cache invalidated")
	for _, socket := range s.all() {
		socket.invalidateSTUN()
	}
}

// interfacePrefixes returns the interface address list, falling back to
// connected-UDP source-address discovery when enumeration fails.
//
// On Android, Go's interface enumeration goes through netlink and is refused by
// SELinux ("avc: denied { bind } ... netlink_route_socket"), so
// net.InterfaceAddrs returns an error and every host candidate disappears: the
// peer then sees a candidate list with srflx only and can never punch on the
// local network. Learning the source address by dialing a public destination
// needs no interface table — the kernel picks the address during route lookup.
func interfacePrefixes(log *slog.Logger) []netip.Prefix {
	addrs, err := net.InterfaceAddrs()
	if err == nil && len(addrs) > 0 {
		out := make([]netip.Prefix, 0, len(addrs))
		for _, a := range addrs {
			if prefix, perr := netip.ParsePrefix(a.String()); perr == nil {
				out = append(out, prefix)
			}
		}
		if len(out) > 0 {
			return out
		}
	}
	if err != nil {
		log.Warn("interface address enumeration failed; using route discovery", "error", err)
	} else {
		log.Warn("interface address enumeration returned nothing; using route discovery")
	}
	out := discoverLocalAddrs()
	for _, prefix := range out {
		log.Info("interface address discovered via route", "addr", prefix.String())
	}
	return out
}

// discoverLocalAddrs learns this host's own addresses per family by connecting a
// UDP socket to a destination and reading back the chosen source address. No
// packets are sent: connect on UDP only performs a route lookup.
func discoverLocalAddrs() []netip.Prefix {
	var out []netip.Prefix
	seen := make(map[netip.Addr]bool)
	for _, network := range []string{"udp4", "udp6"} {
		for _, dest := range routeProbeDestinations(network) {
			conn, err := net.Dial(network, dest)
			if err != nil {
				continue
			}
			local, ok := conn.LocalAddr().(*net.UDPAddr)
			_ = conn.Close()
			if !ok || local == nil {
				continue
			}
			ip, ok := netip.AddrFromSlice(local.IP)
			if !ok {
				continue
			}
			ip = ip.Unmap()
			if !ip.IsGlobalUnicast() && !ip.IsLoopback() {
				continue
			}
			if seen[ip] {
				continue
			}
			seen[ip] = true
			bits := 32
			if ip.Is6() {
				bits = 128
			}
			out = append(out, netip.PrefixFrom(ip, bits))
		}
	}
	return out
}

func routeProbeDestinations(network string) []string {
	if network == "udp6" {
		return []string{"[2606:4700:4700::1111]:53", "[2001:4860:4860::8888]:53"}
	}
	return []string{"8.8.8.8:53", "1.1.1.1:53", "223.5.5.5:53"}
}

func isVirtualOrDeprioritizedIP(ip netip.Addr) bool {
	// Deprioritize carrier-grade NAT (100.64.0.0/10), Docker/WSL/Hyper-V typical private ranges,
	// or ULA IPv6 (fc00::/7) relative to globally routable addresses, without rejecting them outright.
	if ip.Is6() {
		b := ip.As16()
		return (b[0] & 0xfe) == 0xfc // fc00::/7 ULA
	}
	if ip.Is4() {
		b := ip.As4()
		// 172.16.0.0/12 (Docker/WSL2/Hyper-V default vSwitch) or 100.64.0.0/10 (Tailscale/CGNAT)
		if b[0] == 172 && b[1] >= 16 && b[1] <= 31 {
			return true
		}
		if b[0] == 100 && b[1] >= 64 && b[1] <= 127 {
			return true
		}
	}
	return false
}

func (s Sockets) localHostCandidates(add func(netip.AddrPort, string, string)) {
	log := s.logger()
	prefixes := interfacePrefixes(log)
	all := s.all()
	var deprioritized []struct {
		addr   netip.AddrPort
		family string
	}
	// First pass: globally routable & primary LAN host addresses.
	for _, socket := range all {
		local := socket.conn.LocalAddr().(*net.UDPAddr).AddrPort()
		if !local.Addr().IsUnspecified() {
			// A physical socket cannot receive on a TUN, overlay or another
			// adapter's address. Only signal the address it actually owns.
			log.Debug("bound host candidate added", "addr", local.String(), "family", socket.Family)
			add(local, socket.Family, "host")
			continue
		}
		port := local.Port()
		for _, prefix := range prefixes {
			ip := prefix.Addr().Unmap()
			if !ip.IsGlobalUnicast() {
				log.Debug("interface address skipped", "addr", prefix.String(), "reason", "not global unicast")
				continue
			}
			if (socket.Family == "ipv4") != ip.Is4() {
				log.Debug("interface address skipped", "addr", prefix.String(), "reason", "address family mismatch", "socket_family", socket.Family)
				continue
			}
			// Link-local IPv6 (fe80::/10) is only valid on the local link and the
			// zone index does not survive signalling, so peers can never dial it.
			if ip.IsLinkLocalUnicast() {
				log.Debug("interface address skipped", "addr", prefix.String(), "reason", "link-local")
				continue
			}
			ap := netip.AddrPortFrom(ip, port)
			if isVirtualOrDeprioritizedIP(ip) {
				log.Debug("interface address deprioritized", "addr", ap.String(), "family", socket.Family,
					"reason", "virtual/vpn/cgnat")
				deprioritized = append(deprioritized, struct {
					addr   netip.AddrPort
					family string
				}{ap, socket.Family})
				continue
			}
			log.Debug("host candidate added", "addr", ap.String(), "family", socket.Family, "type", "host")
			add(ap, socket.Family, "host")
		}
	}
	// Second pass: virtual/VPN/ULA host addresses.
	for _, d := range deprioritized {
		log.Debug("deprioritized host candidate added", "addr", d.addr.String(), "family", d.family, "type", "host")
		add(d.addr, d.family, "host")
	}
	// Last pass: loopback (only the local selftest needs it, never advertise it
	// to a real peer).
	if allowLoopbackCandidates() {
		for _, socket := range all {
			local := socket.conn.LocalAddr().(*net.UDPAddr).AddrPort()
			if !local.Addr().IsUnspecified() {
				continue
			}
			port := local.Port()
			loop := netip.IPv6Loopback()
			if socket.Family == "ipv4" {
				loop = netip.AddrFrom4([4]byte{127, 0, 0, 1})
			}
			ap := netip.AddrPortFrom(loop, port)
			log.Debug("loopback host candidate added", "addr", ap.String(), "family", socket.Family)
			add(ap, socket.Family, "host")
		}
	} else {
		log.Debug("loopback candidates suppressed", "reason", "no loopback advertising for real peers")
	}
}

// GatherStream immediately returns cached srflx + local host candidates (non-blocking)
// and concurrently refreshes STUN mappings in the background, invoking onCandidate
// for any newly discovered srflx candidate (Trickle ICE).
func (s Sockets) GatherStream(ctx context.Context, servers []string, onCandidate func(signal.Candidate)) []signal.Candidate {
	log := s.logger()
	var result []signal.Candidate
	seen := make(map[string]bool)
	add := func(addr netip.AddrPort, family, kind string) {
		if seen[addr.String()] || len(result) >= MaxCandidates {
			if len(result) >= MaxCandidates {
				log.Debug("candidate dropped", "addr", addr.String(), "family", family, "type", kind, "reason", "candidate limit")
			}
			return
		}
		seen[addr.String()] = true
		result = append(result, signal.Candidate{Addr: addr.String(), Family: family, Type: kind})
	}
	all := s.all()
	type refresh struct {
		socket *Socket
		epoch  uint64
	}
	var needSTUN []refresh
	for _, socket := range all {
		cached, age, epoch := socket.stunSnapshot(servers)
		if cached.IsValid() {
			log.Debug("srflx candidate from cache", "addr", cached.String(), "family", socket.Family,
				"age_ms", age.Milliseconds())
			add(cached, socket.Family, "srflx")
		} else if len(servers) > 0 {
			needSTUN = append(needSTUN, refresh{socket, epoch})
			log.Debug("srflx candidate needs stun", "family", socket.Family)
		}
	}
	s.localHostCandidates(add)
	trickleStarted := len(needSTUN) > 0 && onCandidate != nil
	if trickleStarted {
		log.Info("stun refresh started", "sockets", len(needSTUN), "servers", len(servers),
			"timeout_ms", 2500)
		for _, refresh := range needSTUN {
			socket, epoch := refresh.socket, refresh.epoch
			go func() {
				start := time.Now()
				qctx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
				defer cancel()
				family := "ip4"
				if socket.Family == "ipv6" {
					family = "ip6"
				}
				if addr, err := stun.QueryAny(qctx, socket, family, servers); err == nil && addr.IsValid() {
					socket.setCachedSTUN(addr, servers, epoch)
					log.Info("srflx trickled", "addr", addr.String(), "family", socket.Family,
						"elapsed_ms", time.Since(start).Milliseconds())
					onCandidate(signal.Candidate{Addr: addr.String(), Family: socket.Family, Type: "srflx"})
				} else {
					log.Warn("srflx refresh failed", "family", socket.Family, "error", err,
						"elapsed_ms", time.Since(start).Milliseconds())
				}
			}()
		}
	}
	log.Info("gather stream candidates", "count", len(result), "summary", candidateBrief(result),
		"stun_refresh", trickleStarted)
	return result
}

func (s Sockets) Gather(ctx context.Context, servers []string) []signal.Candidate {
	log := s.logger()
	var result []signal.Candidate
	seen := make(map[string]bool)
	add := func(addr netip.AddrPort, family, kind string) {
		if seen[addr.String()] || len(result) >= MaxCandidates {
			if len(result) >= MaxCandidates {
				log.Debug("candidate dropped", "addr", addr.String(), "family", family, "type", kind, "reason", "candidate limit")
			}
			return
		}
		seen[addr.String()] = true
		result = append(result, signal.Candidate{Addr: addr.String(), Family: family, Type: kind})
	}
	// Query both families concurrently on their QUIC sockets (using cache when fresh).
	type mapping struct {
		addr   netip.AddrPort
		family string
	}
	all := s.all()
	var pending int
	mappings := make(chan mapping, len(all))
	for _, socket := range all {
		cached, age, epoch := socket.stunSnapshot(servers)
		if cached.IsValid() {
			log.Debug("srflx candidate from cache", "addr", cached.String(), "family", socket.Family,
				"age_ms", age.Milliseconds())
			add(cached, socket.Family, "srflx")
			continue
		}
		if len(servers) == 0 {
			log.Debug("stun disabled for gather", "family", socket.Family)
			continue
		}
		pending++
		go func() {
			start := time.Now()
			family := "ip4"
			if socket.Family == "ipv6" {
				family = "ip6"
			}
			m := mapping{family: socket.Family}
			if addr, err := stun.QueryAny(ctx, socket, family, servers); err == nil && addr.IsValid() {
				socket.setCachedSTUN(addr, servers, epoch)
				m.addr = addr
				log.Info("stun mapping gathered", "addr", addr.String(), "family", socket.Family,
					"elapsed_ms", time.Since(start).Milliseconds())
			} else {
				log.Warn("stun mapping failed", "family", socket.Family, "error", err,
					"elapsed_ms", time.Since(start).Milliseconds())
			}
			mappings <- m
		}()
	}
	for range pending {
		m := <-mappings
		if m.addr.IsValid() {
			add(m.addr, m.family, "srflx")
		}
	}
	s.localHostCandidates(add)
	log.Info("gather candidates", "count", len(result), "summary", candidateBrief(result),
		"stun_pending", pending)
	return result
}

// candidateBrief summarises candidate families/types for one log line.
func candidateBrief(candidates []signal.Candidate) string {
	v4, v6, srflx, host := 0, 0, 0, 0
	for _, c := range candidates {
		if c.Family == "ipv6" {
			v6++
		} else {
			v4++
		}
		if c.Type == "srflx" {
			srflx++
		} else {
			host++
		}
	}
	return fmt.Sprintf("v4=%d v6=%d srflx=%d host=%d", v4, v6, srflx, host)
}

func CandidateAddr(candidate signal.Candidate) (netip.AddrPort, error) {
	a, err := netip.ParseAddrPort(candidate.Addr)
	if err != nil {
		return a, err
	}
	ip := a.Addr()
	// Loopback candidates are only meaningful for the in-process loopback
	// selftest; a real peer may never steer us at 127.0.0.0/8 or ::1.
	loopbackOK := ip.IsLoopback() && allowLoopbackCandidates()
	if a.Port() == 0 || ip.Zone() != "" || ip.Is4In6() || (!ip.IsGlobalUnicast() && !loopbackOK) ||
		(ip.Is4() && candidate.Family != "ipv4") || (ip.Is6() && candidate.Family != "ipv6") ||
		(candidate.Type != "host" && candidate.Type != "srflx") {
		return netip.AddrPort{}, fmt.Errorf("invalid candidate %q", candidate.Addr)
	}
	return a, nil
}

// localAddrSet collects this host's own addresses so a peer cannot make us
// probe or spray ourselves by advertising one of our addresses as its own.
func (s Sockets) localAddrSet() map[netip.Addr]bool {
	out := make(map[netip.Addr]bool)
	for _, socket := range s.all() {
		if local, ok := socket.conn.LocalAddr().(*net.UDPAddr); ok && local != nil {
			if ip, ok := netip.AddrFromSlice(local.IP); ok {
				out[ip.Unmap()] = true
			}
		}
	}
	for _, prefix := range interfacePrefixes(s.logger()) {
		out[prefix.Addr().Unmap()] = true
	}
	for _, prefix := range discoverLocalAddrs() {
		out[prefix.Addr().Unmap()] = true
	}
	return out
}

// trustedCandidate reports whether a signaled peer candidate may be contacted
// directly. Private and CGNAT addresses stay allowed here because LAN peers
// advertise them as host candidates; loopback, link-local, multicast,
// broadcast, unspecified and our own addresses never are. Loopback is only
// usable when the selftest opt-in is set.
func trustedCandidate(addr netip.AddrPort, allowLoopback bool, local map[netip.Addr]bool) bool {
	ip := addr.Addr().Unmap()
	if !ip.IsValid() {
		return false
	}
	if ip.IsLoopback() {
		return allowLoopback
	}
	if ip.IsUnspecified() || ip.IsMulticast() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() {
		return false
	}
	if ip.Is4() {
		b := ip.As4()
		if b == [4]byte{255, 255, 255, 255} || b[0] == 0 {
			return false
		}
	}
	if local[ip] {
		// A public address of our own is always off limits: a peer advertising
		// it would aim probes at our own NAT/router-facing surface. Private
		// addresses of this host stay usable for direct probes because two
		// instances on one machine (and the mobile engine e2e fixture) are a
		// legitimate LAN-like path; the spray still never targets them.
		return allowLoopback || ip.IsPrivate()
	}
	return ip.IsGlobalUnicast()
}

// sprayableCandidate is the narrower trust rule for the port-window spray.
// Only globally routable IPv4 addresses are sprayed: spraying a private or
// CGNAT peer would turn our socket into a LAN scanner without any NAT benefit.
func sprayableCandidate(addr netip.AddrPort, allowLoopback bool, local map[netip.Addr]bool) bool {
	ip := addr.Addr().Unmap()
	if !trustedCandidate(addr, allowLoopback, local) {
		return false
	}
	if ip.IsLoopback() {
		return allowLoopback
	}
	if ip.IsPrivate() || isVirtualOrDeprioritizedIP(ip) {
		return false
	}
	return ip.IsGlobalUnicast()
}

func orderEndpoints(received []netip.AddrPort) []netip.AddrPort {
	ordered := make([]netip.AddrPort, 0, len(received))
	for _, a := range received {
		if a.Addr().Is6() {
			ordered = append(ordered, a)
		}
	}
	for _, a := range received {
		if a.Addr().Is4() {
			ordered = append(ordered, a)
		}
	}
	return ordered
}

// Probe exchanges bounded datagrams on every compatible candidate. Returns
// immediately once an IPv6 candidate responds (or when no IPv6 targets exist),
// and otherwise waits a short grace period (60ms) to give IPv6 priority.
func (s Sockets) Probe(ctx context.Context, id uint64, candidates []signal.Candidate, updates <-chan signal.Candidate) ([]netip.AddrPort, error) {
	log := s.logger()
	start := time.Now()
	incoming := make(chan netip.AddrPort, 32)
	for _, socket := range s.all() {
		defer socket.watchProbe(id, incoming)()
	}
	var targets []netip.AddrPort
	seen := make(map[netip.AddrPort]bool)
	hasIPv6Target := false
	local := s.localAddrSet()
	loopbackOK := allowLoopbackCandidates()
	add := func(c signal.Candidate) {
		a, err := CandidateAddr(c)
		if err != nil {
			log.Debug("probe candidate skipped", "addr", c.Addr, "family", c.Family, "type", c.Type,
				"reason", "invalid candidate", "error", err)
			return
		}
		if !trustedCandidate(a, loopbackOK, local) {
			log.Debug("probe candidate skipped", "addr", c.Addr, "family", c.Family, "type", c.Type,
				"reason", "untrusted candidate address")
			return
		}
		if s.For(a) == nil {
			log.Debug("probe candidate skipped", "addr", c.Addr, "family", c.Family, "type", c.Type,
				"reason", "no socket for address family")
			return
		}
		if seen[a] {
			log.Debug("probe candidate skipped", "addr", c.Addr, "reason", "duplicate")
			return
		}
		if len(targets) >= MaxCandidates {
			log.Debug("probe candidate skipped", "addr", c.Addr, "reason", "candidate limit")
			return
		}
		seen[a] = true
		targets = append(targets, a)
		if a.Addr().Is6() {
			hasIPv6Target = true
		}
		log.Debug("probe target added", "target", a.String(), "socket_family", s.For(a).Family,
			"type", c.Type)
	}
	for _, c := range candidates {
		add(c)
	}
	probe := ProbePacket(id)
	var packetsSent, sendErrors, rounds int
	var firstSendErr error
	send := func(to netip.AddrPort) {
		if packetsSent >= maxProbePackets {
			return
		}
		packetsSent++
		if _, err := s.For(to).WriteTo(probe[:], net.UDPAddrFromAddrPort(to)); err != nil {
			sendErrors++
			if firstSendErr == nil {
				firstSendErr = err
			}
		}
	}
	round := func() {
		rounds++
		for _, to := range targets {
			send(to)
		}
	}
	deadline := ""
	if d, ok := ctx.Deadline(); ok {
		deadline = time.Until(d).Round(time.Millisecond).String()
	}
	log.Info("probe started", "id", id, "targets", len(targets), "target_list", addrList(targets),
		"has_ipv6_target", hasIPv6Target, "deadline_in", deadline)
	if len(targets) == 0 {
		log.Warn("probe has no targets", "id", id, "candidates", len(candidates))
	}
	var sendErrLogged bool
	logSendErr := func() {
		if sendErrors > 0 && !sendErrLogged {
			sendErrLogged = true
			log.Warn("probe send failed", "id", id, "packets_sent", packetsSent, "send_errors", sendErrors,
				"error", firstSendErr)
		}
	}
	round()
	logSendErr()
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	var grace <-chan time.Time
	var graceTimer *time.Timer
	defer func() {
		if graceTimer != nil {
			graceTimer.Stop()
		}
	}()
	var received []netip.AddrPort
	finish := func(reason string, err error) ([]netip.AddrPort, error) {
		log.Info("probe finished", "id", id, "reason", reason, "rounds", rounds,
			"packets_sent", packetsSent, "send_errors", sendErrors, "received", len(received),
			"targets", len(targets), "endpoints", addrList(received),
			"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
		if err != nil && len(received) == 0 {
			return nil, err
		}
		return orderEndpoints(received), err
	}
	for {
		select {
		case <-ctx.Done():
			// Preserve any working endpoints already discovered before the deadline expired.
			if len(received) > 0 {
				return finish("deadline with endpoints", nil)
			}
			if len(targets) == 0 {
				return finish("no targets", ErrEmpty)
			}
			return finish("deadline", ErrTimeout)
		case <-ticker.C:
			round()
			logSendErr()
			if rounds%5 == 0 {
				log.Info("probe round progress", "id", id, "rounds", rounds, "packets_sent", packetsSent,
					"send_errors", sendErrors, "targets", len(targets), "received", len(received),
					"elapsed_ms", time.Since(start).Milliseconds())
			}
		case c := <-updates:
			before := len(targets)
			add(c)
			if len(targets) != before {
				log.Debug("probe target trickled", "id", id, "target", targets[len(targets)-1].String())
				send(targets[len(targets)-1])
				logSendErr()
			}
		case from := <-incoming:
			if s.For(from) == nil {
				log.Debug("probe packet ignored", "from", from.String(), "reason", "no socket for address family")
				continue
			}
			// A NAT may send from a new port. Require a signaled peer IP before replying.
			known := false
			for _, to := range targets {
				if to.Addr() == from.Addr() {
					known = true
					break
				}
			}
			if !known {
				log.Debug("probe packet ignored", "from", from.String(), "reason", "source ip was not signaled")
				continue
			}
			duplicate := false
			for _, prior := range received {
				if prior == from {
					duplicate = true
					break
				}
			}
			log.Debug("probe packet received", "from", from.String(), "family", s.For(from).Family,
				"duplicate", duplicate, "received", len(received), "targets", len(targets))
			if duplicate || len(received) == MaxCandidates {
				continue
			}
			received = append(received, from)
			send(from)
			logSendErr()
			// Return immediately if we already got an IPv6 probe or if no IPv6 targets exist;
			// wait at most 60ms otherwise to let an IPv6 probe catch up.
			if from.Addr().Is6() || !hasIPv6Target {
				round()
				return finish("peer replied", nil)
			}
			if grace == nil {
				graceTimer = time.NewTimer(probeGrace)
				grace = graceTimer.C
			}
		case <-grace:
			round()
			return finish("ipv6 grace expired", nil)
		}
	}
}

// SprayOptions bounds a port-window spray.
type SprayOptions struct {
	// Window pre-authorises this many ports on each side of every observed
	// public port. Zero selects DefaultSprayWindow.
	Window int
	// MaxPackets caps the total datagrams one spray may emit. Zero selects
	// DefaultSprayMaxPackets.
	MaxPackets int
}

// SprayResult reports what a spray actually did.
type SprayResult struct {
	Windows  int
	Packets  int
	Failed   int
	Requests int
	Duration time.Duration
	Skipped  string
}

const (
	// DefaultSprayWindow pre-authorises this many ports either side of every
	// observed public port. It stays wide enough to cover typical carrier NAT
	// port bands but no longer turns one signaled address into a 2049-port scan.
	DefaultSprayWindow = 128
	// DefaultSprayMaxPackets caps one spray at 384 datagrams (12 KiB).
	DefaultSprayMaxPackets = 384
	// Callers can widen the window for diagnostics, up to these hard limits.
	maxSprayWindow     = 256
	maxSprayMaxPackets = 512
	// maxSprayWindows limits how many signaled addresses one spray fans out to.
	maxSprayWindows = 4
	// sprayBatch is how many datagrams are emitted before yielding the CPU.
	sprayBatch = 64
)

// Spray pre-authorises a window of peer ports on the local NAT.
//
// A port-restricted NAT only admits packets that arrive from an address *and*
// port this host has already sent to. A symmetric NAT on the far side rewrites
// its source port for every destination, so the port that carries its probe is
// never a port we signalled. Sending one datagram to every port in a window
// around each advertised public port makes the far side admissible: the
// datagrams die at its NAT, but our own NAT has recorded the permission and the
// next packet it sends us - from whatever port it picked - gets through.
func (s Sockets) Spray(ctx context.Context, id uint64, candidates []signal.Candidate, opts SprayOptions) SprayResult {
	log := s.logger()
	start := time.Now()
	window := opts.Window
	if window <= 0 {
		window = DefaultSprayWindow
	}
	if window > maxSprayWindow {
		window = maxSprayWindow
	}
	budget := opts.MaxPackets
	if budget <= 0 {
		budget = DefaultSprayMaxPackets
	}
	if budget > maxSprayMaxPackets {
		budget = maxSprayMaxPackets
	}
	probe := ProbePacket(id)
	result := SprayResult{}
	local := s.localAddrSet()
	loopbackOK := allowLoopbackCandidates()

	type window4 struct {
		ip    netip.Addr
		low   uint16
		high  uint16
		count int
	}
	var windows []window4
	seenWindows := make(map[netip.AddrPort]bool)
	for _, c := range candidates {
		if c.Family != "ipv4" || c.Type != "srflx" {
			continue
		}
		addr, err := CandidateAddr(c)
		if err != nil || !addr.Addr().Is4() || addr.Addr().IsUnspecified() || addr.Port() == 0 {
			continue
		}
		if !sprayableCandidate(addr, loopbackOK, local) {
			continue
		}
		if s.For(addr) == nil {
			continue
		}
		if seenWindows[addr] {
			continue
		}
		if len(windows) >= maxSprayWindows {
			break
		}
		seenWindows[addr] = true
		base := int(addr.Port())
		low, high := base-window, base+window
		if low < 1 {
			low = 1
		}
		if high > 65535 {
			high = 65535
		}
		windows = append(windows, window4{ip: addr.Addr(), low: uint16(low), high: uint16(high),
			count: high - low + 1})
	}
	if len(windows) == 0 {
		result.Skipped = "no trusted public ipv4 srflx candidates"
		result.Duration = time.Since(start)
		return result
	}
	result.Requests = len(windows)
	// Give every window a fair share of the budget so one wide candidate cannot
	// starve the others.
	perWindow := budget / len(windows)
	if perWindow < 1 {
		perWindow = 1
	}
	log.Info("spray starting", "id", id, "windows", len(windows), "window", window,
		"budget", budget, "per_window", perWindow)

	for _, w := range windows {
		step := 1
		if w.count > perWindow {
			step = (w.count + perWindow - 1) / perWindow
		}
		sock := s.For(netip.AddrPortFrom(w.ip, w.low))
		if sock == nil {
			result.Failed++
			continue
		}
		emitted := 0
		for port := int(w.low); port <= int(w.high); port += step {
			if ctx.Err() != nil {
				result.Duration = time.Since(start)
				return result
			}
			if result.Packets >= budget {
				break
			}
			to := netip.AddrPortFrom(w.ip, uint16(port))
			result.Packets++
			emitted++
			if _, err := sock.WriteTo(probe[:], net.UDPAddrFromAddrPort(to)); err != nil {
				result.Failed++
			}
			if emitted%sprayBatch == 0 {
				runtime.Gosched()
			}
		}
		if emitted > 0 {
			result.Windows++
		}
	}
	result.Duration = time.Since(start)
	log.Info("spray finished", "id", id, "windows", result.Windows, "packets", result.Packets,
		"failed", result.Failed, "duration_ms", result.Duration.Milliseconds())
	return result
}

// addrList renders at most 8 endpoints for one log attribute.
func addrList(addrs []netip.AddrPort) string {
	out := make([]string, 0, len(addrs))
	for i, a := range addrs {
		if i >= 8 {
			break
		}
		out = append(out, a.String())
	}
	return strings.Join(out, " ")
}
