package punch

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/signal"
	"nyadesk/net/internal/stun"
)

const MaxCandidates = 16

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

func Open(port int) (Sockets, error) {
	// A configured port applies to both families. Ephemeral ports may differ.
	v6, e6 := Listen("ipv6", port)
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
	// Query both families concurrently on their QUIC sockets. Reserve candidate slots for mappings.
	type mapping struct {
		addr   netip.AddrPort
		family string
	}
	all := s.all()
	mappings := make(chan mapping, len(all))
	for _, socket := range all {
		go func(socket *Socket) {
			family := "ip4"
			if socket.Family == "ipv6" {
				family = "ip6"
			}
			m := mapping{family: socket.Family}
			for _, server := range servers {
				if ctx.Err() != nil {
					break
				}
				if addr, err := stun.Query(ctx, socket, family, server); err == nil {
					m.addr = addr
					break
				}
			}
			mappings <- m
		}(socket)
	}
	for range all {
		m := <-mappings
		if m.addr.IsValid() {
			add(m.addr, m.family, "srflx")
		}
	}
	addrs, _ := net.InterfaceAddrs()
	for _, socket := range all {
		port := uint16(socket.conn.LocalAddr().(*net.UDPAddr).Port)
		loop := netip.IPv6Loopback()
		if socket.Family == "ipv4" {
			loop = netip.AddrFrom4([4]byte{127, 0, 0, 1})
		}
		add(netip.AddrPortFrom(loop, port), socket.Family, "host")
	}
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
			add(netip.AddrPortFrom(ip, port), socket.Family, "host")
		}
	}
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

// Probe exchanges bounded datagrams on every compatible candidate. A short grace
// period lets both peers receive a probe and gives IPv6 priority for QUIC dialing.
func (s Sockets) Probe(ctx context.Context, id uint64, candidates []signal.Candidate, updates <-chan signal.Candidate) ([]netip.AddrPort, error) {
	incoming := make(chan netip.AddrPort, 32)
	for _, socket := range s.all() {
		defer socket.watchProbe(id, incoming)()
	}
	var targets []netip.AddrPort
	seen := make(map[netip.AddrPort]bool)
	add := func(c signal.Candidate) {
		a, err := CandidateAddr(c)
		if err == nil && s.For(a) != nil && !seen[a] && len(targets) < MaxCandidates {
			seen[a] = true
			targets = append(targets, a)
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
	ticker := time.NewTicker(120 * time.Millisecond)
	defer ticker.Stop()
	var grace <-chan time.Time
	var received []netip.AddrPort
	for {
		select {
		case <-ctx.Done():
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
			if grace == nil {
				timer := time.NewTimer(250 * time.Millisecond)
				defer timer.Stop()
				grace = timer.C
			}
		case <-grace:
			round()
			var ordered []netip.AddrPort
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
			return ordered, nil
		}
	}
}
