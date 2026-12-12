package relay

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestRelaySinglePacketAndFallback(t *testing.T) {
	for _, protocol := range []string{"", batchProtocol} {
		t.Run("protocol="+protocol, func(t *testing.T) {
			packet := []byte{0, 1, 42}
			expected := bytes.Clone(packet)
			wire := expected
			var opts websocket.AcceptOptions
			if protocol != "" {
				opts.Subprotocols = []string{protocol}
				wire = append([]byte{0, 3}, expected...)
			}
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				c, err := websocket.Accept(w, r, &opts)
				if err != nil {
					t.Error(err)
					return
				}
				defer c.CloseNow()
				kind, msg, err := c.Read(r.Context())
				if err != nil || kind != websocket.MessageBinary || !bytes.Equal(msg, wire) {
					t.Errorf("unexpected wire data %x: %v", msg, err)
					return
				}
				if err := c.Write(r.Context(), kind, msg); err != nil {
					t.Error(err)
				}
				_, _, _ = c.Read(r.Context())
			}))
			defer srv.Close()
			pc, addr, err := Dial(context.Background(), srv.Client(), srv.URL, "test", "1", "client", "peer")
			if err != nil {
				t.Fatal(err)
			}
			defer pc.Close()
			pc.SetDeadline(time.Now().Add(3 * time.Second))
			if _, err := pc.WriteTo(packet, addr); err != nil {
				t.Fatal(err)
			}
			clear(packet)
			buf := make([]byte, maxRelayPacket)
			n, _, err := pc.ReadFrom(buf)
			if err != nil || !bytes.Equal(buf[:n], expected) {
				t.Fatalf("single packet: %x %v", buf[:n], err)
			}
		})
	}
}

func TestBatchBoundsAndDeadline(t *testing.T) {
	var records [maxBatchCount][]byte
	for _, invalid := range [][]byte{nil, {0}, {0, 0}, {0, 1, 42, 0}, {0, 2, 1}, bytes.Repeat([]byte{0, 1, 42}, 17)} {
		if splitBatch(invalid, &records) != 0 {
			t.Fatalf("accepted %x", invalid)
		}
	}
	pc := &PacketConn{outgoing: make(chan []byte, 1), writeWake: make(chan struct{}), closed: make(chan struct{})}
	for _, bad := range [][]byte{nil, make([]byte, maxRelayPacket+1)} {
		if _, err := pc.WriteTo(bad, nil); err == nil {
			t.Fatal("invalid write accepted")
		}
	}
	if _, err := pc.WriteTo([]byte{1}, nil); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { _, err := pc.WriteTo([]byte{2}, nil); done <- err }()
	pc.SetWriteDeadline(time.Now().Add(-time.Second))
	select {
	case err := <-done:
		if !errors.Is(err, timeoutError{}) {
			t.Fatalf("expected timeout: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("blocked writer did not wake")
	}
}
