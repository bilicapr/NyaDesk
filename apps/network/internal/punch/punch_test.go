package punch

import (
	"bytes"
	"context"
	"errors"
	"net"
	"net/netip"
	"testing"
	"time"

	"nyadesk/net/internal/signal"
)

func TestProbePacket(t *testing.T) {
	const id = 0x0807060504030201
	packet := ProbePacket(id)
	want := []byte{0x0e, 0x59, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8}
	if !bytes.Equal(packet[:12], want) || packet[0]&0xc0 != 0 {
		t.Fatalf("header = %x", packet[:12])
	}
	if got, ok := ParseProbe(packet[:]); !ok || got != id {
		t.Fatalf("ParseProbe = %x, %v", got, ok)
	}
	if _, ok := ParseProbe(packet[:11]); ok {
		t.Fatal("accepted a truncated probe")
	}
	packet[0] = 0x4e
	if _, ok := ParseProbe(packet[:]); ok {
		t.Fatal("accepted a QUIC short packet prefix")
	}
}

func TestProbeSeesPeerProbeSentBeforeRoundStarted(t *testing.T) {
	// Loopback candidates are accepted only with the selftest opt-in.
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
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
	peer := func(s *Socket) signal.Candidate {
		addr := *s.conn.LocalAddr().(*net.UDPAddr)
		addr.IP = net.IPv4(127, 0, 0, 1)
		return signal.Candidate{Addr: addr.String(), Family: "ipv4", Type: "host"}
	}
	const id = 4242
	// b is the peer that probes first, exactly like a host that already sent its
	// answer while the caller's signaling message is still in flight. Its probes
	// reach a before a has registered any watcher.
	listen := ProbePacket(id)
	for range 3 {
		if _, err := b.WriteTo(listen[:], net.UDPAddrFromAddrPort(netip.MustParseAddrPort(peer(a).Addr))); err != nil {
			t.Fatal(err)
		}
	}
	// a.early[id] is a pointer in the map, so a missing key yields nil rather
	// than an empty entry; read it through a guarded helper.
	bufferedEarly := func() int {
		a.mu.Lock()
		defer a.mu.Unlock()
		if entry := a.early[id]; entry != nil {
			return len(entry.srcs)
		}
		return 0
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if bufferedEarly() > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	buffered := bufferedEarly()
	if buffered == 0 {
		t.Fatal("peer probes were not remembered before the round started")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	start := time.Now()
	endpoints, err := (Sockets{IPv4: a}).Probe(ctx, id, []signal.Candidate{peer(b)}, nil)
	if err != nil {
		t.Fatalf("probe round did not use the remembered probes: %v", err)
	}
	if len(endpoints) == 0 {
		t.Fatal("probe round returned no endpoint")
	}
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("probe round waited %v instead of using the remembered probes", elapsed)
	}
}

func TestProbeRoundOverSharedIPv4Socket(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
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
	peer := func(s *Socket) signal.Candidate {
		addr := *s.conn.LocalAddr().(*net.UDPAddr)
		addr.IP = net.IPv4(127, 0, 0, 1)
		return signal.Candidate{Addr: addr.String(), Family: "ipv4", Type: "host"}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	result := make(chan error, 1)
	go func() {
		_, err := (Sockets{IPv4: a}).Probe(ctx, 42, []signal.Candidate{peer(b)}, nil)
		result <- err
	}()
	if _, err := (Sockets{IPv4: b}).Probe(ctx, 42, []signal.Candidate{peer(a)}, nil); err != nil {
		t.Fatal(err)
	}
	if err := <-result; err != nil {
		t.Fatal(err)
	}
	canceled, stop := context.WithCancel(ctx)
	stop()
	if _, err := (Sockets{IPv4: a}).Probe(canceled, 43, nil, nil); !errors.Is(err, ErrEmpty) {
		t.Fatalf("empty candidate round: %v", err)
	}
}
