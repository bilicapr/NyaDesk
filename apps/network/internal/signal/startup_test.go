package signal

import (
	"context"
	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"net"
	"net/http"
	"net/http/httptest"
	"nyadesk/net/internal/device"
	"sync/atomic"
	"testing"
	"time"
)

func TestStartupTLSRecovery(t *testing.T) {
	if testing.Short() {
		t.Skip("uses real TLS deadlines")
	}
	for _, cold := range []bool{false, true} {
		id, err := device.Load(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		s := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			c, e := websocket.Accept(w, r, nil)
			if e != nil {
				return
			}
			defer c.CloseNow()
			if _, _, e = c.Read(r.Context()); e == nil {
				_ = wsjson.Write(r.Context(), c, Message{Type: "hello_ok", Proto: 1, DeviceID: id.ID})
			}
		}))
		defer s.Close()
		client := New(s.URL, id)
		client.http = s.Client()
		tr := client.http.Transport.(*http.Transport)
		tr.TLSHandshakeTimeout = 4 * time.Second
		var calls atomic.Int32
		tr.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
			if calls.Add(1) == 1 {
				a, b := net.Pipe()
				go func() {
					defer b.Close()
					buf := make([]byte, 4096)
					for {
						if _, e := b.Read(buf); e != nil {
							return
						}
					}
				}()
				return a, nil
			}
			return (&net.Dialer{}).DialContext(ctx, network, address)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		start := time.Now()
		var ready time.Duration
		dial := func(first bool) error {
			_, e := client.connection(ctx, "test", first, func(Message) {}, func(ok bool, _ error) {
				if ok {
					ready = time.Since(start)
				}
			})
			return e
		}
		err = dial(cold)
		elapsed := time.Since(start)
		if err == nil || ready != 0 || tr.TLSHandshakeTimeout != 4*time.Second {
			cancel()
			t.Fatal("unexpected first attempt", err, ready)
		}
		<-time.After(reconnectDelay(0))
		err = dial(false)
		cancel()
		t.Logf("cold=%t first=%v ready=%v", cold, elapsed, ready)
		if ready == 0 || calls.Load() != 2 {
			t.Fatal("recovery failed", err)
		}
		if cold && elapsed >= 4*time.Second {
			t.Error("cold deadline not applied")
		}
	}
}
