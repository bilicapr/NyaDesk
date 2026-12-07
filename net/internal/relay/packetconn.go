// Package relay provides a net.PacketConn adapter backed by an authenticated
// WebSocket binary channel (/v1/relay) so end-to-end TLS 1.3 QUIC traffic can
// transparently traverse symmetric NATs when direct UDP hole punching fails.
package relay

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

const (
	maxRelayPacket = 4096
	readQueueCap   = 256
)

type relayAddr string

func (a relayAddr) Network() string { return "relay" }
func (a relayAddr) String() string  { return string(a) }

type timeoutError struct{}

func (timeoutError) Error() string   { return "i/o timeout" }
func (timeoutError) Timeout() bool   { return true }
func (timeoutError) Temporary() bool { return true }

// PacketConn adapts a single WebSocket binary tunnel into a net.PacketConn
// suitable for quic.Transport. All QUIC packets remain end-to-end encrypted.
type PacketConn struct {
	conn       *websocket.Conn
	local      net.Addr
	remote     net.Addr
	ctx        context.Context
	cancel     context.CancelFunc
	incoming   chan []byte
	closed     chan struct{}
	closeOnce  sync.Once
	writeMu    sync.Mutex
	deadlineMu sync.Mutex
	readDL     time.Time
	writeDL    time.Time
	readWake   chan struct{}
}

// Dial connects to <baseURL>/v1/relay?session_id=...&role=...&peer=... using
// Bearer token authentication and returns a PacketConn plus the synthetic remote address.
func Dial(ctx context.Context, httpClient *http.Client, baseURL, token, sessionID, role, peerID string) (*PacketConn, net.Addr, error) {
	if baseURL == "" || token == "" || sessionID == "" {
		return nil, nil, errors.New("missing relay parameters")
	}
	u := strings.TrimRight(baseURL, "/") + "/v1/relay?session_id=" + url.QueryEscape(sessionID) +
		"&role=" + url.QueryEscape(role) + "&peer=" + url.QueryEscape(peerID)
	dialCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(dialCtx, u, &websocket.DialOptions{
		HTTPClient: httpClient,
		HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}},
	})
	if err != nil {
		return nil, nil, err
	}
	conn.SetReadLimit(maxRelayPacket)
	pctx, pcancel := context.WithCancel(context.Background())
	peerRole := "host"
	if role == "host" {
		peerRole = "client"
	}
	pc := &PacketConn{
		conn:     conn,
		local:    relayAddr("relay://" + sessionID + "/" + role),
		remote:   relayAddr("relay://" + sessionID + "/" + peerRole),
		ctx:      pctx,
		cancel:   pcancel,
		incoming: make(chan []byte, readQueueCap),
		closed:   make(chan struct{}),
		readWake: make(chan struct{}, 1),
	}
	go pc.readLoop()
	return pc, pc.remote, nil
}

func (p *PacketConn) readLoop() {
	defer p.Close()
	for {
		typ, data, err := p.conn.Read(p.ctx)
		if err != nil {
			return
		}
		if typ != websocket.MessageBinary || len(data) == 0 {
			continue
		}
		select {
		case p.incoming <- data:
		case <-p.closed:
			return
		default:
			// UDP-like semantics: drop oldest or incoming packet when receive queue overflows
			// rather than deadlocking the WebSocket reader.
		}
	}
}

func (p *PacketConn) ReadFrom(buf []byte) (int, net.Addr, error) {
	for {
		select {
		case data := <-p.incoming:
			n := copy(buf, data)
			return n, p.remote, nil
		default:
		}

		p.deadlineMu.Lock()
		dl := p.readDL
		p.deadlineMu.Unlock()

		var timer *time.Timer
		var timerC <-chan time.Time
		if !dl.IsZero() {
			wait := time.Until(dl)
			if wait <= 0 {
				return 0, nil, timeoutError{}
			}
			timer = time.NewTimer(wait)
			timerC = timer.C
		}

		select {
		case data := <-p.incoming:
			if timer != nil {
				timer.Stop()
			}
			n := copy(buf, data)
			return n, p.remote, nil
		case <-p.closed:
			if timer != nil {
				timer.Stop()
			}
			return 0, nil, net.ErrClosed
		case <-timerC:
			return 0, nil, timeoutError{}
		case <-p.readWake:
			if timer != nil {
				timer.Stop()
			}
		}
	}
}

func (p *PacketConn) WriteTo(buf []byte, _ net.Addr) (int, error) {
	select {
	case <-p.closed:
		return 0, net.ErrClosed
	default:
	}
	p.deadlineMu.Lock()
	dl := p.writeDL
	p.deadlineMu.Unlock()
	if !dl.IsZero() && time.Until(dl) <= 0 {
		return 0, timeoutError{}
	}

	// Never wrap a single write in a short context deadline. coder/websocket
	// closes the whole connection when the context expires (conn.go, the
	// setupWriteTimeout path), so one congested second would kill the entire
	// relay session instead of just dropping a packet. Close() stays the only
	// interrupt source; quic-go's own PTO and the session write timeout
	// (session.go) are responsible for convergence.
	p.writeMu.Lock()
	err := p.conn.Write(p.ctx, websocket.MessageBinary, buf)
	p.writeMu.Unlock()
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			return 0, timeoutError{}
		}
		if errors.Is(err, context.Canceled) {
			return 0, net.ErrClosed
		}
		if errors.Is(err, io.EOF) {
			return 0, net.ErrClosed
		}
		return 0, err
	}
	return len(buf), nil
}

func (p *PacketConn) Close() error {
	p.closeOnce.Do(func() {
		close(p.closed)
		p.cancel()
		_ = p.conn.CloseNow()
	})
	return nil
}

func (p *PacketConn) LocalAddr() net.Addr { return p.local }

func (p *PacketConn) SetDeadline(t time.Time) error {
	_ = p.SetReadDeadline(t)
	return p.SetWriteDeadline(t)
}

func (p *PacketConn) SetReadDeadline(t time.Time) error {
	p.deadlineMu.Lock()
	p.readDL = t
	p.deadlineMu.Unlock()
	select {
	case p.readWake <- struct{}{}:
	default:
	}
	return nil
}

func (p *PacketConn) SetWriteDeadline(t time.Time) error {
	p.deadlineMu.Lock()
	p.writeDL = t
	p.deadlineMu.Unlock()
	return nil
}
