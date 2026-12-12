package relay

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
)

// Only the test transport suppresses the subprotocol offer, reproducing a
// pre-batching peer without introducing a legacy switch in the client API.
type legacyTransport struct{}

func (legacyTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	req := r.Clone(r.Context())
	req.Header.Del("Sec-WebSocket-Protocol")
	return http.DefaultTransport.RoundTrip(req)
}

func TestLocalRelayThroughput(t *testing.T) {
	base := os.Getenv("NYA_BENCH_URL")
	if base == "" {
		t.Skip("run node test/relay_throughput.mjs from apps/server")
	}
	u, err := url.Parse(base)
	if err != nil || u.Hostname() != "127.0.0.1" {
		t.Fatal("loopback required")
	}
	a, b := os.Getenv("NYA_BENCH_A"), os.Getenv("NYA_BENCH_B")
	const size, count, window = 1200, 8192, 128
	frames := make([][size]byte, count)
	for i := range frames {
		rand.Read(frames[i][:])
		binary.BigEndian.PutUint32(frames[i][:], uint32(i))
	}
	for _, mode := range []struct {
		name, session string
		tx, rx        bool
	}{
		{"new-new", "301", true, true}, {"new-old", "302", true, false}, {"old-new", "303", false, true},
	} {
		t.Run(mode.name, func(t *testing.T) {
			dial := func(token, peer, role string, batch bool) *PacketConn {
				client := &http.Client{}
				if !batch {
					client.Transport = legacyTransport{}
				}
				id, _, _ := strings.Cut(peer, ".")
				pc, _, err := Dial(context.Background(), client, base, token, mode.session, role, id, slog.New(slog.NewTextHandler(io.Discard, nil)))
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { pc.Close() })
				if (pc.outgoing != nil) != batch {
					t.Fatalf("%s: unexpected batch negotiation", role)
				}
				return pc
			}
			sender, receiver := dial(a, b, "client", mode.tx), dial(b, a, "host", mode.rx)
			var buf [maxRelayPacket]byte
			var rates []float64
			for round := 0; round <= 6; round++ {
				start := time.Now()
				for offset := 0; offset < count; offset += window {
					deadline := time.Now().Add(10 * time.Second)
					sender.SetWriteDeadline(deadline)
					receiver.SetReadDeadline(deadline)
					for i := offset; i < offset+window; i++ {
						if n, err := sender.WriteTo(frames[i][:], sender.remote); err != nil || n != size {
							t.Fatalf("write %d: %d %v", i, n, err)
						}
					}
					var seen [window]bool
					for range window {
						n, _, err := receiver.ReadFrom(buf[:])
						if err != nil || n != size {
							t.Fatalf("read at %d: %d %v", offset, n, err)
						}
						i := int(binary.BigEndian.Uint32(buf[:]))
						if i < offset || i >= offset+window || seen[i-offset] || !bytes.Equal(buf[:n], frames[i][:]) {
							t.Fatalf("unexpected datagram %d at %d", i, offset)
						}
						seen[i-offset] = true
					}
				}
				mbps := float64(size*count*8) / time.Since(start).Seconds() / 1e6
				if round > 0 {
					rates = append(rates, mbps)
					t.Logf("round %d: %.3f Mbps", round, mbps)
				}
			}
			slices.Sort(rates)
			median := (rates[2] + rates[3]) / 2
			t.Logf("%s median: %.3f Mbps", mode.name, median)
			if mode.tx && mode.rx && median < 30 {
				t.Error("below 30 Mbps")
			}
		})
	}
}
