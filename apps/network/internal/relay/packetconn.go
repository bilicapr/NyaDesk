// Package relay provides a net.PacketConn adapter backed by an authenticated
// WebSocket binary channel (/v1/relay) so end-to-end TLS 1.3 QUIC traffic can
// transparently traverse symmetric NATs when direct UDP hole punching fails.
package relay

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"nyadesk/net/internal/config"
)

const (
	maxRelayPacket = 4096
	readQueueCap   = 256
	relayStatEvery = 2 * time.Second
)

// Credential sources label which trust domain a relay credential came from. The
// label is diagnostic only; the secret itself is never logged.
const (
	// CredentialDeviceToken is the signaling device token, usable only on a relay
	// that shares the signaling origin.
	CredentialDeviceToken = "device_token"
	// CredentialRelayToken is an explicitly configured relay credential
	// (settings relay_token) for a relay on another origin.
	CredentialRelayToken = "relay_token"
)

// ErrCredentialScope rejects a dial whose credential was issued for a different
// origin. The check happens before any network I/O, so the credential is never
// transmitted.
var ErrCredentialScope = errors.New("relay credential scope does not cover the relay origin")

// Auth is the credential presented to the relay endpoint. Scope names the origin
// (scheme://host:port) the token belongs to; Dial refuses to send the token to
// any other origin, so a signaling device token can never reach a cross-origin
// relay even if a caller mislabels it.
//
// Long-term, Scope is where a server-issued, relay-scoped credential (short TTL,
// audience = relay origin) plugs in: it replaces Token/Source without touching
// the QUIC or session layers.
type Auth struct {
	// Token is the bearer credential for <baseURL>/v1/relay.
	Token string
	// Scope is the origin the token was issued for.
	Scope string
	// Source is CredentialDeviceToken or CredentialRelayToken (diagnostics only).
	Source string
}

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
	log        *slog.Logger
	sessionID  string
	role       string
	peerRole   string
	local      net.Addr
	remote     net.Addr
	ctx        context.Context
	cancel     context.CancelFunc
	incoming   chan []byte
	outgoing   chan []byte // nil unless the server selected batchProtocol
	writeWake  chan struct{}
	closed     chan struct{}
	closeOnce  sync.Once
	writeMu    sync.Mutex
	deadlineMu sync.Mutex
	readDL     time.Time
	writeDL    time.Time
	readWake   chan struct{}

	// Aggregated write counters: one log line per relayStatEvery-ish window
	// instead of one per QUIC datagram.
	wrAttempts atomic.Uint64
	wrBytes    atomic.Uint64
	wrErrors   atomic.Uint64
	wrUsSum    atomic.Uint64
	wrUsMax    atomic.Uint64
}

func componentLogger() *slog.Logger { return slog.Default().With("component", "relay") }

func (p *PacketConn) logger() *slog.Logger {
	if p != nil && p.log != nil {
		return p.log
	}
	return componentLogger()
}

func tokenPrefix(token string) string {
	if len(token) <= 4 {
		return ""
	}
	return token[:4]
}

// relayHost keeps only scheme+host so a configured relay base path or query is
// never mistaken for a secret in diagnostics.
func relayHost(raw string) string {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return raw
	}
	return u.Scheme + "://" + u.Host
}

// Dial connects to <baseURL>/v1/relay?session_id=...&role=...&peer=... using
// Bearer token authentication and returns a PacketConn plus the synthetic remote address.
//
// The caller asserts that token is valid for baseURL itself; the credential is
// scoped to that origin. Production signaling code uses DialAuth so a token
// issued for one origin can never be presented to another.
func Dial(ctx context.Context, httpClient *http.Client, baseURL, token, sessionID, role, peerID string, logs ...*slog.Logger) (*PacketConn, net.Addr, error) {
	return DialAuth(ctx, httpClient, baseURL, Auth{Token: token, Scope: baseURL, Source: CredentialRelayToken}, sessionID, role, peerID, logs...)
}

// DialAuth is Dial with an explicit credential whose scope is checked: auth.Scope
// must cover the relay origin, otherwise the dial is rejected before the request
// is sent.
func DialAuth(ctx context.Context, httpClient *http.Client, baseURL string, auth Auth, sessionID, role, peerID string, logs ...*slog.Logger) (*PacketConn, net.Addr, error) {
	log := componentLogger()
	if len(logs) > 0 && logs[0] != nil {
		log = logs[0].With("component", "relay")
	}
	log = log.With("session_id", sessionID, "role", role, "peer", peerID)
	start := time.Now()
	if baseURL == "" || auth.Token == "" || sessionID == "" {
		log.Warn("relay dial rejected", "reason", "missing relay parameters", "has_base_url", baseURL != "",
			"has_token", auth.Token != "", "has_session", sessionID != "")
		return nil, nil, errors.New("missing relay parameters")
	}
	if !config.SameOrigin(baseURL, auth.Scope) {
		log.Warn("relay dial rejected", "reason", "credential scope mismatch",
			"endpoint", relayHost(baseURL), "credential_scope", relayHost(auth.Scope),
			"credential_source", auth.Source)
		return nil, nil, fmt.Errorf("%w: %s credential for %s cannot be presented to %s",
			ErrCredentialScope, auth.Source, relayHost(auth.Scope), relayHost(baseURL))
	}
	u := strings.TrimRight(baseURL, "/") + "/v1/relay?session_id=" + url.QueryEscape(sessionID) +
		"&role=" + url.QueryEscape(role) + "&peer=" + url.QueryEscape(peerID)
	log.Info("relay websocket dialing", "endpoint", relayHost(baseURL),
		"credential_source", auth.Source, "credential_scope", relayHost(auth.Scope),
		"token_prefix", tokenPrefix(auth.Token), "token_len", len(auth.Token))
	dialCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(dialCtx, u, &websocket.DialOptions{
		HTTPClient:   httpClient,
		Subprotocols: []string{batchProtocol},
		HTTPHeader:   http.Header{"Authorization": []string{"Bearer " + auth.Token}},
	})
	if err != nil {
		log.Warn("relay websocket dial failed", "endpoint", relayHost(baseURL),
			"elapsed_ms", time.Since(start).Milliseconds(), "close_code", int(websocket.CloseStatus(err)),
			"error", err)
		return nil, nil, err
	}
	if conn.Subprotocol() == batchProtocol {
		conn.SetReadLimit(maxBatchBytes)
	} else {
		conn.SetReadLimit(maxRelayPacket)
	}
	pctx, pcancel := context.WithCancel(context.Background())
	peerRole := "host"
	if role == "host" {
		peerRole = "client"
	}
	pc := &PacketConn{
		conn:      conn,
		log:       log,
		sessionID: sessionID,
		role:      role,
		peerRole:  peerRole,
		local:     relayAddr("relay://" + sessionID + "/" + role),
		remote:    relayAddr("relay://" + sessionID + "/" + peerRole),
		ctx:       pctx,
		cancel:    pcancel,
		incoming:  make(chan []byte, readQueueCap),
		closed:    make(chan struct{}),
		readWake:  make(chan struct{}, 1),
	}
	log.Info("relay websocket connected", "endpoint", relayHost(baseURL),
		"local", pc.local.String(), "remote", pc.remote.String(),
		"elapsed_ms", time.Since(start).Milliseconds())
	if conn.Subprotocol() == batchProtocol {
		pc.outgoing = make(chan []byte, 4*maxBatchCount)
		pc.writeWake = make(chan struct{})
		go pc.writeLoop()
	}
	go pc.readLoop()
	return pc, pc.remote, nil
}

func (p *PacketConn) readLoop() {
	log := p.logger()
	start := time.Now()
	var packets, bytes, drops, ignored uint64
	lastStat := time.Now()
	defer p.Close()
	stat := func() {
		now := time.Now()
		if now.Sub(lastStat) < relayStatEvery {
			return
		}
		if packets > 0 || drops > 0 || ignored > 0 {
			log.Info("relay rx summary", "packets", packets, "bytes", bytes, "drops", drops,
				"ignored", ignored, "interval_ms", now.Sub(lastStat).Milliseconds())
		}
		packets, bytes, drops, ignored = 0, 0, 0, 0
		lastStat = now
	}
	for {
		typ, data, err := p.conn.Read(p.ctx)
		if err != nil {
			log.Warn("relay websocket read ended", "error", err,
				"close_code", int(websocket.CloseStatus(err)),
				"packets", packets, "bytes", bytes, "drops", drops,
				"session_age_ms", time.Since(start).Milliseconds())
			return
		}
		if typ != websocket.MessageBinary || len(data) == 0 {
			ignored++
			stat()
			continue
		}
		var records [maxBatchCount][]byte
		records[0] = data
		count := 1
		if p.outgoing != nil {
			count = splitBatch(data, &records)
			if count == 0 {
				log.Warn("invalid relay batch")
				return
			}
		}
		for _, packet := range records[:count] {
			packets++
			bytes += uint64(len(packet))
			select {
			case p.incoming <- packet:
			case <-p.closed:
				return
			default:
				// Preserve UDP-like overflow semantics per datagram.
				drops++
			}
		}
		stat()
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
	t0 := time.Now()
	var err error
	if p.outgoing != nil {
		err = p.enqueue(buf)
	} else {
		p.writeMu.Lock()
		err = p.conn.Write(p.ctx, websocket.MessageBinary, buf)
		p.writeMu.Unlock()
	}
	us := uint64(time.Since(t0).Microseconds())
	attempts := p.wrAttempts.Add(1)
	if err == nil {
		p.wrBytes.Add(uint64(len(buf)))
		p.wrUsSum.Add(us)
		for {
			cur := p.wrUsMax.Load()
			if us <= cur || p.wrUsMax.CompareAndSwap(cur, us) {
				break
			}
		}
	} else {
		p.wrErrors.Add(1)
	}
	if attempts%200 == 0 {
		total := attempts
		errs := p.wrErrors.Load()
		writes := total - errs
		sum := p.wrUsSum.Load()
		avgMs := 0.0
		if writes > 0 {
			avgMs = float64(sum) / float64(writes) / 1000.0
		}
		p.logger().Info("relay tx summary", "writes", writes, "attempts", total,
			"errors", errs, "bytes", p.wrBytes.Load(),
			"avg_ms", avgMs, "max_ms", float64(p.wrUsMax.Load())/1000.0,
			"last_write_ms", float64(us)/1000.0, "last_bytes", len(buf))
	}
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
		select {
		case <-p.closed:
		default:
			p.logger().Info("relay closed", "session_id", p.sessionID, "role", p.role,
				"remote", p.remote.String(), "attempts", p.wrAttempts.Load(),
				"bytes", p.wrBytes.Load(), "errors", p.wrErrors.Load(),
				"max_write_ms", float64(p.wrUsMax.Load())/1000.0)
		}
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
	if p.writeWake != nil {
		close(p.writeWake)
		p.writeWake = make(chan struct{})
	}
	p.deadlineMu.Unlock()
	return nil
}
