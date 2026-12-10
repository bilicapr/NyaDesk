package punch

import (
	"bytes"
	"context"
	"errors"
	"net"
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

func TestProbeRoundOverSharedIPv4Socket(t *testing.T) {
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
