package punch

import (
	"context"
	"net"
	"net/netip"
	"testing"
	"time"

	"nyadesk/net/internal/signal"
)

func sprayCandidate(t *testing.T, s *Socket) signal.Candidate {
	t.Helper()
	addr := *s.conn.LocalAddr().(*net.UDPAddr)
	addr.IP = net.IPv4(127, 0, 0, 1)
	return signal.Candidate{Addr: addr.String(), Family: "ipv4", Type: "srflx"}
}

func TestSprayWalksTheWindowAroundTheObservedPort(t *testing.T) {
	// This loopback peer is a selftest fixture, not a real signaled candidate.
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	a, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	peer, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()
	candidate := sprayCandidate(t, peer)
	port := netip.MustParseAddrPort(candidate.Addr).Port()
	const id = 9001

	result := (Sockets{IPv4: a}).Spray(context.Background(), id, []signal.Candidate{candidate},
		SprayOptions{Window: 2})
	if result.Skipped != "" {
		t.Fatalf("spray skipped: %s", result.Skipped)
	}
	if result.Windows != 1 {
		t.Fatalf("windows = %d, want 1", result.Windows)
	}
	// window 2 around the observed port is five datagrams, all of which fit in
	// the default budget.
	if result.Packets != 5 {
		t.Fatalf("packets = %d, want 5", result.Packets)
	}
	if result.Failed != 0 {
		t.Fatalf("failed = %d, want 0", result.Failed)
	}

	// The datagram addressed to the observed port is the one that actually
	// reaches the peer; the rest die at the far side, which is the whole point.
	// The peer's own read loop remembers it as an early probe.
	deadline := time.Now().Add(2 * time.Second)
	var sources []netip.AddrPort
	for time.Now().Before(deadline) {
		peer.mu.Lock()
		if p := peer.early[id]; p != nil {
			sources = append([]netip.AddrPort(nil), p.srcs...)
		}
		peer.mu.Unlock()
		if len(sources) > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if len(sources) == 0 {
		t.Fatalf("peer did not receive the spray addressed to port %d", port)
	}
	local := *a.conn.LocalAddr().(*net.UDPAddr)
	for _, src := range sources {
		if src.Port() != uint16(local.Port) {
			t.Fatalf("peer saw source port %d, want the sprayer's %d", src.Port(), local.Port)
		}
	}
}

func TestSprayRespectsThePacketBudget(t *testing.T) {
	a, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	candidate := signal.Candidate{Addr: "203.0.113.9:20000", Family: "ipv4", Type: "srflx"}

	result := (Sockets{IPv4: a}).Spray(context.Background(), 7, []signal.Candidate{candidate},
		SprayOptions{Window: 1000, MaxPackets: 12})
	if result.Packets > 12 {
		t.Fatalf("packets = %d, want at most the 12 packet budget", result.Packets)
	}
	if result.Packets == 0 {
		t.Fatal("spray emitted nothing")
	}
	// The sampled window still has to reach both edges of the range.
	if result.Windows != 1 {
		t.Fatalf("windows = %d, want 1", result.Windows)
	}
}

func TestSpraySkipsCandidatesThatCanNotBeSprayed(t *testing.T) {
	a, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	candidates := []signal.Candidate{
		{Addr: "203.0.113.9:5000", Family: "ipv6", Type: "srflx"},
		{Addr: "127.0.0.1:5000", Family: "ipv4", Type: "host"},
		{Addr: "0.0.0.0:5000", Family: "ipv4", Type: "srflx"},
	}
	result := (Sockets{IPv4: a}).Spray(context.Background(), 1, candidates, SprayOptions{})
	if result.Packets != 0 {
		t.Fatalf("packets = %d, want 0", result.Packets)
	}
	if result.Skipped == "" {
		t.Fatal("spray did not explain why it was skipped")
	}
}

func TestSprayStopsWhenTheContextIsDone(t *testing.T) {
	a, err := Listen("ipv4", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	candidate := signal.Candidate{Addr: "203.0.113.9:20000", Family: "ipv4", Type: "srflx"}
	result := (Sockets{IPv4: a}).Spray(ctx, 1, []signal.Candidate{candidate},
		SprayOptions{Window: 1000})
	if result.Packets != 0 {
		t.Fatalf("packets = %d after cancellation, want 0", result.Packets)
	}
}
