package punch

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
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
	cancel       context.CancelFunc
	done         chan struct{}
	mu           sync.Mutex
	transactions map[[12]byte]watchSTUN
	probes       map[uint64]chan netip.AddrPort
	cachedSTUN   netip.AddrPort
	cachedAt     time.Time
}

func (s *Socket) getCachedSTUN() (netip.AddrPort, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cachedSTUN.IsValid() && time.Since(s.cachedAt) < stunCacheTTL {
		return s.cachedSTUN, true
	}
	return netip.AddrPort{}, false
}

func (s *Socket) setCachedSTUN(addr netip.AddrPort) {
	s.mu.Lock()
	s.cachedSTUN = addr
	s.cachedAt = time.Now()
	s.mu.Unlock()
}

func (s *Socket) invalidateSTUN() {
	s.mu.Lock()
	s.cachedSTUN = netip.AddrPort{}
	s.cachedAt = time.Time{}
	s.mu.Unlock()
}

func Listen(family string, port int) (*Socket, error) {
	if family != "ipv4" && family != "ipv6" {
		return nil, errors.New("unknown UDP address family")
	}
	network := "udp4"
	if family == "ipv6" {
		network = "udp6"
	}
	conn, err := net.ListenUDP(network, &net.UDPAddr{Port: port})
	if err != nil {
		return nil, err
	}
	tuneUDPBuffers(conn)
	ctx, cancel := context.WithCancel(context.Background())
	s := &Socket{
		Transport: &quic.Transport{Conn: conn}, Family: family, conn: conn,
		cancel: cancel, done: make(chan struct{}),
		transactions: make(map[[12]byte]watchSTUN), probes: make(map[uint64]chan netip.AddrPort),
	}
	// The first call enables demultiplexing synchronously before any sends.
	ready, stop := context.WithCancel(ctx)
	stop()
	if _, _, err := s.Transport.ReadNonQUICPacket(ready, nil); err != nil && !errors.Is(err, context.Canceled) {
		cancel()
		s.Transport.Close()
		conn.Close()
		return nil, err
	}
	go s.read(ctx)
	return s, nil
}

func tuneUDPBuffers(conn *net.UDPConn) {
	if err := conn.SetReadBuffer(4 << 20); err != nil {
		_ = conn.SetReadBuffer(2 << 20)
	}
	if err := conn.SetWriteBuffer(4 << 20); err != nil {
		_ = conn.SetWriteBuffer(2 << 20)
	}
}

func (s *Socket) Close() {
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
	s.mu.Unlock()
	return func() { s.mu.Lock(); delete(s.probes, id); s.mu.Unlock() }
}

func (s *Socket) read(ctx context.Context) {
	defer close(s.done)
	var b [2048]byte
	for {
		n, remote, err := s.Transport.ReadNonQUICPacket(ctx, b[:])
		if err != nil {
			return
		}
		a, ok := remote.(*net.UDPAddr)
		if !ok {
			continue
		}
		from := a.AddrPort()
		from = netip.AddrPortFrom(from.Addr().Unmap(), from.Port())
		p := b[:n]
		s.mu.Lock()
		if id, ok := ParseProbe(p); ok {
			if ch := s.probes[id]; ch != nil {
				select {
				case ch <- from:
				default:
				}
			}
		} else if id, ok := stun.Transaction(p); ok {
			if w, found := s.transactions[id]; found && w.remote == from {
				select {
				case w.packets <- append([]byte(nil), p...):
				default:
				}
			}
		}
		s.mu.Unlock()
	}
}

type Sockets struct{ IPv4, IPv6 *Socket }

// allowLoopbackCandidates keeps 127.0.0.1 / ::1 in the candidate list. Only the
// in-process loopback selftest wants those: advertising them to a real peer can
// never work and only crowds the probe rounds. Read per call so tests can set it
// with t.Setenv.
func allowLoopbackCandidates() bool {
	return os.Getenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES") == "1"
}

// hasRoutableIPv6 reports whether any interface carries a non-loopback,
// non-link-local IPv6 address. Without one a udp6 socket can only produce
// candidates the peer cannot reach (fe80:: means nothing outside the local
// link), which used to flood the offer with dead paths and stall hole punching.
func hasRoutableIPv6() bool {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return false
	}
	for _, a := range addrs {
		prefix, err := netip.ParsePrefix(a.String())
		if err != nil {
			continue
		}
		ip := prefix.Addr().Unmap()
		if ip.Is6() && ip.IsGlobalUnicast() && !ip.IsLinkLocalUnicast() && !ip.IsLoopback() {
			return true
		}
	}
	return false
}

func Open(port int) (Sockets, error) {
	// A configured port applies to both families. Ephemeral ports may differ.
	// Skip the IPv6 socket entirely when the host has no routable IPv6: binding
	// one still succeeds (dual stack) but every candidate it yields is dead.
	var v6 *Socket
	var e6 error
	if hasRoutableIPv6() {
		v6, e6 = Listen("ipv6", port)
	}
	v4, e4 := Listen("ipv4", port)
	if v4 == nil && v6 == nil {
		return Sockets{}, errors.Join(e4, e6)
	}
	return Sockets{v4, v6}, nil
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
	for _, socket := range s.all() {
		go func(socket *Socket) {
			qctx, cancel := context.WithTimeout(ctx, 3*time.Second)
			defer cancel()
			family := "ip4"
			if socket.Family == "ipv6" {
				family = "ip6"
			}
			if addr, err := stun.QueryAny(qctx, socket, family, servers); err == nil && addr.IsValid() {
				socket.setCachedSTUN(addr)
			}
		}(socket)
	}
}

// InvalidateSTUNCache clears cached STUN mappings (e.g. after a local network change).
func (s Sockets) InvalidateSTUNCache() {
	for _, socket := range s.all() {
		socket.invalidateSTUN()
	}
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
	addrs, _ := net.InterfaceAddrs()
	all := s.all()
	var deprioritized []struct {
		addr   netip.AddrPort
		family string
	}
	// First pass: globally routable & primary LAN host addresses.
	for _, socket := range all {
		port := uint16(socket.conn.LocalAddr().(*net.UDPAddr).Port)
		for _, a := range addrs {
			prefix, err := netip.ParsePrefix(a.String())
			if err != nil {
				continue
			}
			ip := prefix.Addr().Unmap()
			if !ip.IsGlobalUnicast() || (socket.Family == "ipv4") != ip.Is4() {
				continue
			}
			// Link-local IPv6 (fe80::/10) is only valid on the local link and the
			// zone index does not survive signalling, so peers can never dial it.
			if ip.IsLinkLocalUnicast() {
				continue
			}
			ap := netip.AddrPortFrom(ip, port)
			if isVirtualOrDeprioritizedIP(ip) {
				deprioritized = append(deprioritized, struct {
					addr   netip.AddrPort
					family string
				}{ap, socket.Family})
				continue
			}
			add(ap, socket.Family, "host")
		}
	}
	// Second pass: virtual/VPN/ULA host addresses.
	for _, d := range deprioritized {
		add(d.addr, d.family, "host")
	}
	// Last pass: loopback (only the local selftest needs it, never advertise it
	// to a real peer).
	if allowLoopbackCandidates() {
		for _, socket := range all {
			port := uint16(socket.conn.LocalAddr().(*net.UDPAddr).Port)
			loop := netip.IPv6Loopback()
			if socket.Family == "ipv4" {
				loop = netip.AddrFrom4([4]byte{127, 0, 0, 1})
			}
			add(netip.AddrPortFrom(loop, port), socket.Family, "host")
		}
	}
}

// GatherStream immediately returns cached srflx + local host candidates (non-blocking)
// and concurrently refreshes STUN mappings in the background, invoking onCandidate
// for any newly discovered srflx candidate (Trickle ICE).
func (s Sockets) GatherStream(ctx context.Context, servers []string, onCandidate func(signal.Candidate)) []signal.Candidate {
	var result []signal.Candidate
	seen := make(map[string]bool)
	add := func(addr netip.AddrPort, family, kind string) {
		if seen[addr.String()] || len(result) >= MaxCandidates {
			return
		}
		seen[addr.String()] = true
		result = append(result, signal.Candidate{Addr: addr.String(), Family: family, Type: kind})
	}
	all := s.all()
	var needSTUN []*Socket
	for _, socket := range all {
		if cached, ok := socket.getCachedSTUN(); ok {
			add(cached, socket.Family, "srflx")
		} else if len(servers) > 0 {
			needSTUN = append(needSTUN, socket)
		}
	}
	s.localHostCandidates(add)

	if len(needSTUN) > 0 && onCandidate != nil {
		for _, socket := range needSTUN {
			go func(socket *Socket) {
				qctx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
				defer cancel()
				family := "ip4"
				if socket.Family == "ipv6" {
					family = "ip6"
				}
				if addr, err := stun.QueryAny(qctx, socket, family, servers); err == nil && addr.IsValid() {
					socket.setCachedSTUN(addr)
					onCandidate(signal.Candidate{Addr: addr.String(), Family: socket.Family, Type: "srflx"})
				}
			}(socket)
		}
	}
	return result
}

func (s Sockets) Gather(ctx context.Context, servers []string) []signal.Candidate {
	var result []signal.Candidate
	seen := make(map[string]bool)
	add := func(addr netip.AddrPort, family, kind string) {
		if seen[addr.String()] || len(result) >= MaxCandidates {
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
		if cached, ok := socket.getCachedSTUN(); ok {
			add(cached, socket.Family, "srflx")
			continue
		}
		if len(servers) == 0 {
			continue
		}
		pending++
		go func(socket *Socket) {
			family := "ip4"
			if socket.Family == "ipv6" {
				family = "ip6"
			}
			m := mapping{family: socket.Family}
			if addr, err := stun.QueryAny(ctx, socket, family, servers); err == nil && addr.IsValid() {
				socket.setCachedSTUN(addr)
				m.addr = addr
			}
			mappings <- m
		}(socket)
	}
	for range pending {
		m := <-mappings
		if m.addr.IsValid() {
			add(m.addr, m.family, "srflx")
		}
	}
	s.localHostCandidates(add)
	return result
}

func CandidateAddr(candidate signal.Candidate) (netip.AddrPort, error) {
	a, err := netip.ParseAddrPort(candidate.Addr)
	if err != nil {
		return a, err
	}
	ip := a.Addr()
	if a.Port() == 0 || ip.Zone() != "" || ip.Is4In6() || (!ip.IsGlobalUnicast() && !ip.IsLoopback()) ||
		(ip.Is4() && candidate.Family != "ipv4") || (ip.Is6() && candidate.Family != "ipv6") ||
		(candidate.Type != "host" && candidate.Type != "srflx") {
		return netip.AddrPort{}, fmt.Errorf("invalid candidate %q", candidate.Addr)
	}
	return a, nil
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
	incoming := make(chan netip.AddrPort, 32)
	for _, socket := range s.all() {
		defer socket.watchProbe(id, incoming)()
	}
	var targets []netip.AddrPort
	seen := make(map[netip.AddrPort]bool)
	hasIPv6Target := false
	add := func(c signal.Candidate) {
		a, err := CandidateAddr(c)
		if err == nil && s.For(a) != nil && !seen[a] && len(targets) < MaxCandidates {
			seen[a] = true
			targets = append(targets, a)
			if a.Addr().Is6() {
				hasIPv6Target = true
			}
		}
	}
	for _, c := range candidates {
		add(c)
	}
	probe := ProbePacket(id)
	send := func(to netip.AddrPort) { _, _ = s.For(to).WriteTo(probe[:], net.UDPAddrFromAddrPort(to)) }
	round := func() {
		for _, to := range targets {
			send(to)
		}
	}
	round()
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
	for {
		select {
		case <-ctx.Done():
			// Preserve any working endpoints already discovered before the deadline expired.
			if len(received) > 0 {
				return orderEndpoints(received), nil
			}
			if len(targets) == 0 {
				return nil, ErrEmpty
			}
			return nil, ErrTimeout
		case <-ticker.C:
			round()
		case c := <-updates:
			before := len(targets)
			add(c)
			if len(targets) != before {
				send(targets[len(targets)-1])
			}
		case from := <-incoming:
			if s.For(from) == nil {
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
				continue
			}
			duplicate := false
			for _, prior := range received {
				if prior == from {
					duplicate = true
					break
				}
			}
			if duplicate || len(received) == MaxCandidates {
				continue
			}
			received = append(received, from)
			send(from)
			// Return immediately if we already got an IPv6 probe or if no IPv6 targets exist;
			// wait at most 60ms otherwise to let an IPv6 probe catch up.
			if from.Addr().Is6() || !hasIPv6Target {
				round()
				return orderEndpoints(received), nil
			}
			if grace == nil {
				graceTimer = time.NewTimer(probeGrace)
				grace = graceTimer.C
			}
		case <-grace:
			round()
			return orderEndpoints(received), nil
		}
	}
}
