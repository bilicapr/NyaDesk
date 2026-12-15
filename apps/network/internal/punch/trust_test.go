package punch

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"nyadesk/net/internal/signal"
)

func TestCandidateTrustRules(t *testing.T) {
	self := map[netip.Addr]bool{
		netip.MustParseAddr("198.51.100.9"): true,
		netip.MustParseAddr("192.168.1.50"): true,
	}
	tests := []struct {
		name     string
		addr     string
		loopback bool
		probeOK  bool
		sprayOK  bool
	}{
		{"public srflx", "203.0.113.9:20000", false, true, true},
		{"private host for LAN", "192.168.1.10:5000", false, true, false},
		{"ula host for LAN", "[fd00::10]:5000", false, true, false},
		{"cgnat srflx", "100.64.1.2:5000", false, true, false},
		{"docker range srflx", "172.17.0.2:5000", false, true, false},
		{"own address", "198.51.100.9:20000", false, false, false},
		{"own private LAN address for same-host probe", "192.168.1.50:20000", false, true, false},
		{"loopback denied by default", "127.0.0.1:5000", false, false, false},
		{"loopback selftest opt-in", "127.0.0.1:5000", true, true, true},
		{"unspecified", "0.0.0.0:5000", false, false, false},
		{"broadcast", "255.255.255.255:5000", false, false, false},
		{"link local", "169.254.10.20:5000", false, false, false},
		{"multicast", "224.0.0.1:5000", false, false, false},
		{"ipv6 multicast", "[ff02::1]:5000", false, false, false},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			addr := netip.MustParseAddrPort(tc.addr)
			if got := trustedCandidate(addr, tc.loopback, self); got != tc.probeOK {
				t.Fatalf("trustedCandidate(%s) = %v, want %v", tc.addr, got, tc.probeOK)
			}
			if got := sprayableCandidate(addr, tc.loopback, self); got != tc.sprayOK {
				t.Fatalf("sprayableCandidate(%s) = %v, want %v", tc.addr, got, tc.sprayOK)
			}
		})
	}
}

func TestCandidateAddrRejectsLoopbackWithoutSelftestOptIn(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "")
	if _, err := CandidateAddr(signal.Candidate{Addr: "127.0.0.1:5000", Family: "ipv4", Type: "host"}); err == nil {
		t.Fatal("loopback candidate accepted without the selftest opt-in")
	}
	if _, err := CandidateAddr(signal.Candidate{Addr: "[::1]:5000", Family: "ipv6", Type: "srflx"}); err == nil {
		t.Fatal("IPv6 loopback candidate accepted without the selftest opt-in")
	}
	if _, err := CandidateAddr(signal.Candidate{Addr: "192.168.1.10:5000", Family: "ipv4", Type: "host"}); err != nil {
		t.Fatalf("private LAN host candidate rejected: %v", err)
	}
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	if _, err := CandidateAddr(signal.Candidate{Addr: "127.0.0.1:5000", Family: "ipv4", Type: "host"}); err != nil {
		t.Fatalf("loopback candidate rejected with the selftest opt-in: %v", err)
	}
}

func TestSprayRejectsUntrustedCandidates(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "")
	a, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	candidates := []signal.Candidate{
		{Addr: "127.0.0.1:5000", Family: "ipv4", Type: "srflx"},
		{Addr: "192.168.1.10:5000", Family: "ipv4", Type: "srflx"},
		{Addr: "10.0.0.5:5000", Family: "ipv4", Type: "srflx"},
		{Addr: "100.64.1.2:5000", Family: "ipv4", Type: "srflx"},
		{Addr: "169.254.10.20:5000", Family: "ipv4", Type: "srflx"},
		{Addr: "224.0.0.1:5000", Family: "ipv4", Type: "srflx"},
		{Addr: "255.255.255.255:5000", Family: "ipv4", Type: "srflx"},
		{Addr: "203.0.113.9:5000", Family: "ipv4", Type: "host"},
	}
	result := (Sockets{IPv4: a}).Spray(context.Background(), 1, candidates, SprayOptions{Window: 16})
	if result.Packets != 0 || result.Windows != 0 {
		t.Fatalf("spray contacted untrusted candidates: %+v", result)
	}
	if result.Skipped == "" {
		t.Fatal("spray did not explain why it was skipped")
	}
}

func TestSprayClampsWindowBudgetAndFanOut(t *testing.T) {
	a, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	single := []signal.Candidate{{Addr: "203.0.113.9:20000", Family: "ipv4", Type: "srflx"}}
	def := (Sockets{IPv4: a}).Spray(context.Background(), 11, single, SprayOptions{})
	if want := 2*DefaultSprayWindow + 1; def.Packets != want {
		t.Fatalf("default spray packets = %d, want %d", def.Packets, want)
	}
	if def.Packets > DefaultSprayMaxPackets {
		t.Fatalf("default spray exceeded its budget: %d", def.Packets)
	}
	clamped := (Sockets{IPv4: a}).Spray(context.Background(), 12, single, SprayOptions{Window: 100000, MaxPackets: 100000})
	// The widened window is clamped to maxSprayWindow (±256 ports) and the
	// step sampler keeps the datagram count inside the hard packet budget.
	if clamped.Packets == 0 || clamped.Packets > maxSprayMaxPackets {
		t.Fatalf("clamped spray packets = %d, want 1..%d", clamped.Packets, maxSprayMaxPackets)
	}
	if clamped.Packets < def.Packets {
		t.Fatalf("widened spray emitted %d packets, fewer than the default %d", clamped.Packets, def.Packets)
	}
	many := make([]signal.Candidate, 0, 8)
	for i := range 8 {
		many = append(many, signal.Candidate{Addr: netip.AddrPortFrom(netip.AddrFrom4([4]byte{203, 0, 113, byte(10 + i)}), 20000).String(), Family: "ipv4", Type: "srflx"})
	}
	fan := (Sockets{IPv4: a}).Spray(context.Background(), 13, many, SprayOptions{})
	if fan.Windows > maxSprayWindows {
		t.Fatalf("spray fanned out to %d windows, want at most %d", fan.Windows, maxSprayWindows)
	}
	if fan.Packets > DefaultSprayMaxPackets {
		t.Fatalf("spray packets = %d, want at most %d", fan.Packets, DefaultSprayMaxPackets)
	}
}

func TestProbeRejectsLoopbackUnlessSelftestOptIn(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "")
	a, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	b, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	addr := *b.conn.LocalAddr().(*net.UDPAddr)
	addr.IP = net.IPv4(127, 0, 0, 1)
	candidate := signal.Candidate{Addr: addr.String(), Family: "ipv4", Type: "host"}
	ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
	defer cancel()
	endpoints, err := (Sockets{IPv4: a}).Probe(ctx, 71, []signal.Candidate{candidate}, nil)
	if !errors.Is(err, ErrEmpty) || len(endpoints) != 0 {
		t.Fatalf("loopback probe = (%v, %v), want ErrEmpty without endpoints", endpoints, err)
	}
	b.mu.Lock()
	remembered := b.early[71]
	b.mu.Unlock()
	if remembered != nil {
		t.Fatal("loopback probe reached the peer without the selftest opt-in")
	}
}

func TestProbeStopsAtPacketBudget(t *testing.T) {
	a, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	var logs bytes.Buffer
	sockets := Sockets{IPv4: a, log: slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelInfo}))}
	candidates := make([]signal.Candidate, 0, MaxCandidates)
	for i := range MaxCandidates {
		candidates = append(candidates, signal.Candidate{Addr: netip.AddrPortFrom(netip.AddrFrom4([4]byte{203, 0, 113, 9}), uint16(20000+i)).String(), Family: "ipv4", Type: "srflx"})
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2200*time.Millisecond)
	defer cancel()
	_, err = sockets.Probe(ctx, 72, candidates, nil)
	if !errors.Is(err, ErrTimeout) {
		t.Fatalf("probe err = %v, want ErrTimeout", err)
	}
	if !strings.Contains(logs.String(), "packets_sent="+itoa(maxProbePackets)) {
		t.Fatalf("probe did not stop at the %d packet budget: %s", maxProbePackets, logs.String())
	}
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var b [20]byte
	i := len(b)
	for n > 0 {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
	}
	return string(b[i:])
}
