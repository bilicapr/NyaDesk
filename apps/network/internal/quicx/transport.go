package quicx

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"math/big"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/punch"
)

const alpn = "nyadesk/1"
const sniSuffix = ".nyadesk.invalid"
const streamTimeout = 5 * time.Second

var ErrPeerIdentity = errors.New("TLS certificate does not match the signaled peer identity")
var ErrAuth = errors.New("QUIC session authorization failed")

type Handshake = handshake
type Expected = expected

type handshake struct {
	conn    *quic.Conn
	stream  *quic.Stream
	reader  *bufio.Reader
	request controlMessage
	err     error
}

func (h handshake) Close()               { h.conn.CloseWithError(0, "session ended") }
func (h handshake) RemoteAddr() net.Addr { return h.conn.RemoteAddr() }

type PeerIdentity struct {
	ID                string
	DeviceFingerprint string
	CertFingerprint   string
}

type expected struct {
	peer   PeerIdentity
	result chan handshake
	used   bool
}

type Transport struct {
	sockets   punch.Sockets
	cert      tls.Certificate
	log       *slog.Logger
	listeners []*quic.Listener
	ctx       context.Context
	cancel    context.CancelFunc
	wg        sync.WaitGroup
	mu        sync.Mutex
	expected  map[string]*expected
}

func componentLogger() *slog.Logger { return slog.Default().With("component", "quicx") }

func (t *Transport) logger() *slog.Logger {
	if t != nil && t.log != nil {
		return t.log
	}
	return componentLogger()
}

func New(ctx context.Context, sockets punch.Sockets, id *device.Identity, logs ...*slog.Logger) (*Transport, error) {
	log := componentLogger()
	if len(logs) > 0 && logs[0] != nil {
		log = logs[0].With("component", "quicx")
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return nil, err
	}
	now := time.Now()
	template := x509.Certificate{
		SerialNumber: serial, NotBefore: now.Add(-time.Minute), NotAfter: now.AddDate(1, 0, 0),
		KeyUsage:    x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, &template, &template, id.Public, id.Private)
	if err != nil {
		log.Warn("quic certificate creation failed", "error", err)
		return nil, err
	}
	ctx, cancel := context.WithCancel(ctx)
	t := &Transport{
		sockets: sockets, cert: tls.Certificate{Certificate: [][]byte{der}, PrivateKey: id.Private},
		log: log, ctx: ctx, cancel: cancel, expected: make(map[string]*expected),
	}
	for _, socket := range []*punch.Socket{sockets.IPv6, sockets.IPv4} {
		if socket == nil {
			continue
		}
		tlsConfig := t.tlsConfig(true)
		tlsConfig.GetConfigForClient = t.serverConfig
		l, err := socket.Transport.Listen(tlsConfig, quicConfig(true))
		if err != nil {
			log.Warn("quic listener failed", "family", socket.Family, "error", err)
			t.Close()
			return nil, err
		}
		t.listeners = append(t.listeners, l)
		log.Info("quic listener started", "family", socket.Family, "alpn", alpn,
			"addr", l.Addr().String())
		t.wg.Add(1)
		go t.accept(l)
	}
	return t, nil
}

func (t *Transport) Close() {
	t.logger().Info("quic transport closing", "listeners", len(t.listeners))
	t.cancel()
	for _, l := range t.listeners {
		l.Close()
	}
	t.wg.Wait()
}

// The receive windows are sized for a high-BDP path, not a LAN. A relayed
// session measured ~1.8 s of queued RTT against a 187 ms signaling RTT because
// the initial windows (512 KiB stream / 1 MiB connection) capped the flow at
// roughly 2 Mbit/s at that latency, so the sender backlogged instead of pacing.
// 8 Mbit/s at 1.8 s of RTT needs ~1.8 MiB in flight; these values leave room
// for 4x that before the receiver window becomes the limit again.
func quicConfig(server bool) *quic.Config {
	streams := int64(-1)
	if server {
		streams = 16
	}
	return &quic.Config{
		HandshakeIdleTimeout:           3 * time.Second,
		MaxIdleTimeout:                 25 * time.Second,
		KeepAlivePeriod:                8 * time.Second,
		MaxIncomingStreams:             streams,
		MaxIncomingUniStreams:          -1,
		Allow0RTT:                      false,
		InitialStreamReceiveWindow:     4 << 20,
		MaxStreamReceiveWindow:         16 << 20,
		InitialConnectionReceiveWindow: 8 << 20,
		MaxConnectionReceiveWindow:     32 << 20,
	}
}

// relayHandshakeTimeout is longer than the direct one on purpose: a relayed
// handshake crosses a WebSocket pump (two extra hops plus the relay worker), so
// the peer may only start answering seconds after the first Initial. A 3 s idle
// timeout aborted a healthy relayed handshake in the field.
const relayHandshakeTimeout = 10 * time.Second

func relayQuicConfig(server bool) *quic.Config {
	cfg := quicConfig(server)
	cfg.HandshakeIdleTimeout = relayHandshakeTimeout
	return cfg
}

func (t *Transport) tlsConfig(server bool) *tls.Config {
	cfg := &tls.Config{
		MinVersion: tls.VersionTLS13, NextProtos: []string{alpn}, Certificates: []tls.Certificate{t.cert},
		SessionTicketsDisabled: true,
	}
	if server {
		cfg.ClientAuth = tls.RequireAnyClientCert
	}
	return cfg
}

func checkPin(raw [][]byte, peer PeerIdentity) error {
	if len(raw) != 1 {
		return ErrPeerIdentity
	}
	cert, err := x509.ParseCertificate(raw[0])
	if err != nil {
		return err
	}
	return verifyIdentity(cert, peer)
}

func verifyIdentity(cert *x509.Certificate, peer PeerIdentity) error {
	pub, ok := cert.PublicKey.(ed25519.PublicKey)
	if !ok || fingerprint(cert) != peer.CertFingerprint || device.ID(pub) != peer.ID {
		return ErrPeerIdentity
	}
	if peer.DeviceFingerprint != "" && device.Fingerprint(pub) != peer.DeviceFingerprint {
		return ErrPeerIdentity
	}
	return nil
}

func fingerprint(cert *x509.Certificate) string {
	digest := sha256.Sum256(cert.RawSubjectPublicKeyInfo)
	return hex.EncodeToString(digest[:])
}

func (t *Transport) serverConfig(hello *tls.ClientHelloInfo) (*tls.Config, error) {
	session, tagged := strings.CutSuffix(hello.ServerName, sniSuffix)
	t.mu.Lock()
	e := t.expected[session]
	pending := len(t.expected)
	t.mu.Unlock()
	none := pending == 0
	t.logger().Debug("quic client hello", "sni_session", session, "sni_tagged", tagged,
		"expected", e != nil, "pending_sessions", pending)
	if (tagged && e == nil) || none {
		t.logger().Debug("tls client hello rejected", "reason", "no accepted incoming session",
			"sni_session", session, "sni_tagged", tagged)
		return nil, errors.New("no accepted incoming session")
	}
	cfg := t.tlsConfig(true)
	cfg.VerifyPeerCertificate = func(raw [][]byte, _ [][]*x509.Certificate) error {
		if tagged {
			err := checkPin(raw, e.peer)
			if err != nil && errors.Is(err, ErrPeerIdentity) {
				t.logger().Warn("peer identity mismatch", "session_id", session, "role", "host",
					"reason", "certificate pin mismatch")
				// Only the handshake routed to this explicitly accepted session can report a pin mismatch.
				select {
				case e.result <- handshake{err: err}:
				default:
				}
			}
			return err
		}
		// Interoperate with peers that do not provide a session SNI. The auth
		// message must subsequently bind this verified key to its exact session.
		t.mu.Lock()
		defer t.mu.Unlock()
		if len(raw) == 1 {
			cert, err := x509.ParseCertificate(raw[0])
			if err != nil {
				t.logger().Warn("peer certificate parse failed", "error", err)
				return err
			}
			for _, p := range t.expected {
				if verifyIdentity(cert, p.peer) == nil {
					return nil
				}
			}
		}
		t.logger().Warn("peer identity mismatch", "session_id", session, "role", "host",
			"reason", "certificate does not match any expected peer")
		return ErrPeerIdentity
	}
	return cfg, nil
}

func (t *Transport) Dial(ctx context.Context, addr netip.AddrPort, id string, peer PeerIdentity) (*quic.Conn, error) {
	log := t.logger()
	start := time.Now()
	log.Debug("quic dial started", "session_id", id, "addr", addr.String(),
		"family", t.sockets.For(addr).Family)
	cfg := t.tlsConfig(false)
	cfg.ServerName = id + sniSuffix
	// Self-signed peer identities are authenticated by the paired SPKI, including on this client side.
	cfg.InsecureSkipVerify = true
	cfg.VerifyPeerCertificate = func(raw [][]byte, _ [][]*x509.Certificate) error {
		err := checkPin(raw, peer)
		if err != nil {
			log.Warn("peer identity mismatch", "session_id", id, "role", "ui", "addr", addr.String(),
				"reason", "certificate pin mismatch")
		}
		return err
	}
	conn, err := t.sockets.For(addr).Transport.Dial(ctx, net.UDPAddrFromAddrPort(addr), cfg, quicConfig(false))
	if err != nil {
		log.Debug("quic dial failed", "session_id", id, "addr", addr.String(),
			"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
		return nil, err
	}
	log.Info("quic dial connected", "session_id", id, "addr", addr.String(),
		"remote", conn.RemoteAddr().String(), "elapsed_ms", time.Since(start).Milliseconds(),
		"quic_version", conn.ConnectionState().Version.String(),
		"tls_version", tlsVersionName(conn.ConnectionState().TLS.Version))
	return conn, nil
}

// DialPacketConn dials a peer over a custom net.PacketConn (e.g. WebSocket UDP relay)
// using the exact same TLS 1.3 + SPKI pinning and QUIC configuration as direct UDP.
func (t *Transport) DialPacketConn(ctx context.Context, pc net.PacketConn, remote net.Addr, id string, peer PeerIdentity) (*quic.Conn, func(), error) {
	log := t.logger()
	start := time.Now()
	log.Info("relay quic dial started", "session_id", id, "remote", remote.String(),
		"local", pc.LocalAddr().String())
	cfg := t.tlsConfig(false)
	cfg.ServerName = id + sniSuffix
	cfg.InsecureSkipVerify = true
	cfg.VerifyPeerCertificate = func(raw [][]byte, _ [][]*x509.Certificate) error {
		err := checkPin(raw, peer)
		if err != nil {
			log.Warn("peer identity mismatch", "session_id", id, "role", "ui", "transport", "relay",
				"reason", "certificate pin mismatch")
		}
		return err
	}
	tr := &quic.Transport{Conn: pc}
	conn, err := tr.Dial(ctx, remote, cfg, relayQuicConfig(false))
	if err != nil {
		log.Warn("relay quic dial failed", "session_id", id, "remote", remote.String(),
			"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
		_ = tr.Close()
		_ = pc.Close()
		return nil, nil, err
	}
	log.Info("relay quic dial connected", "session_id", id, "remote", conn.RemoteAddr().String(),
		"elapsed_ms", time.Since(start).Milliseconds(),
		"quic_version", conn.ConnectionState().Version.String(),
		"tls_version", tlsVersionName(conn.ConnectionState().TLS.Version))
	cleanup := func() {
		_ = tr.Close()
		_ = pc.Close()
	}
	return conn, cleanup, nil
}

// AcceptPacketConn accepts a single expected session over a custom net.PacketConn
// (e.g. WebSocket UDP relay) with full TLS 1.3 + SPKI identity pinning and stream 0 auth read.
func (t *Transport) AcceptPacketConn(ctx context.Context, pc net.PacketConn, id string, peer PeerIdentity) (handshake, func(), error) {
	log := t.logger()
	start := time.Now()
	log.Info("relay quic accept started", "session_id", id, "local", pc.LocalAddr().String())
	cfg := t.tlsConfig(true)
	cfg.VerifyPeerCertificate = func(raw [][]byte, _ [][]*x509.Certificate) error {
		err := checkPin(raw, peer)
		if err != nil {
			log.Warn("peer identity mismatch", "session_id", id, "role", "host", "transport", "relay",
				"reason", "certificate pin mismatch")
		}
		return err
	}
	tr := &quic.Transport{Conn: pc}
	l, err := tr.Listen(cfg, relayQuicConfig(true))
	if err != nil {
		log.Warn("relay quic listener failed", "session_id", id, "error", err)
		_ = tr.Close()
		_ = pc.Close()
		return handshake{}, nil, err
	}
	cleanup := func() {
		_ = l.Close()
		_ = tr.Close()
		_ = pc.Close()
	}
	c, err := l.Accept(ctx)
	if err != nil {
		log.Warn("relay quic accept failed", "session_id", id, "error", err,
			"elapsed_ms", time.Since(start).Milliseconds())
		cleanup()
		return handshake{}, nil, err
	}
	log.Debug("relay quic connection accepted", "session_id", id, "remote", c.RemoteAddr().String(),
		"elapsed_ms", time.Since(start).Milliseconds())
	// Stop accepting any additional connections on this single-session relay listener.
	_ = l.Close()
	streamCtx, cancel := context.WithTimeout(ctx, streamTimeout)
	defer cancel()
	stream, err := c.AcceptStream(streamCtx)
	if err != nil {
		log.Warn("relay auth stream failed", "session_id", id, "error", err)
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, err
	}
	if stream.StreamID() != 0 {
		log.Warn("relay auth stream rejected", "session_id", id, "stream_id", stream.StreamID(),
			"reason", "expected stream 0")
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, ErrAuth
	}
	stream.SetReadDeadline(time.Now().Add(streamTimeout))
	r := lineReader(stream)
	var req controlMessage
	if err := readJSON(r, &req); err != nil {
		log.Warn("relay auth message read failed", "session_id", id, "error", err)
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, err
	}
	stream.SetReadDeadline(time.Time{})
	if req.Type != "auth" || req.SessionID != id {
		log.Warn("relay auth message rejected", "session_id", id, "type", req.Type,
			"request_session", req.SessionID)
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, ErrAuth
	}
	state := c.ConnectionState().TLS
	if len(state.PeerCertificates) != 1 || verifyIdentity(state.PeerCertificates[0], peer) != nil {
		log.Warn("peer identity mismatch", "session_id", id, "role", "host", "transport", "relay",
			"reason", "verified certificate does not match signaled peer")
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, ErrPeerIdentity
	}
	log.Info("relay quic connection authorized", "session_id", id, "remote", c.RemoteAddr().String(),
		"elapsed_ms", time.Since(start).Milliseconds())
	return handshake{conn: c, stream: stream, reader: r, request: req}, cleanup, nil
}

// tlsVersionName renders a TLS version number for connection diagnostics.
func tlsVersionName(v uint16) string {
	switch v {
	case tls.VersionTLS13:
		return "TLS1.3"
	case tls.VersionTLS12:
		return "TLS1.2"
	default:
		return fmt.Sprintf("0x%04x", v)
	}
}

func (t *Transport) Expect(id string, peer PeerIdentity) (*expected, func()) {
	e := &expected{peer: peer, result: make(chan handshake, 1)}
	t.mu.Lock()
	t.expected[id] = e
	t.mu.Unlock()
	return e, func() {
		t.mu.Lock()
		if t.expected[id] == e {
			delete(t.expected, id)
		}
		select {
		case leftover := <-e.result:
			if leftover.conn != nil {
				leftover.conn.CloseWithError(1, "session ended")
			}
		default:
		}
		t.mu.Unlock()
	}
}

func (t *Transport) accept(l *quic.Listener) {
	defer t.wg.Done()
	sem := make(chan struct{}, 16)
	for {
		c, err := l.Accept(t.ctx)
		if err != nil {
			if t.ctx.Err() == nil {
				t.logger().Warn("quic accept loop stopped", "error", err)
			} else {
				t.logger().Debug("quic accept loop stopped", "reason", "transport closed")
			}
			return
		}
		select {
		case sem <- struct{}{}:
			t.wg.Add(1)
			go func() { defer t.wg.Done(); defer func() { <-sem }(); t.route(c) }()
		default:
			t.logger().Warn("quic connection rejected", "reason", "too many pending connections",
				"remote", c.RemoteAddr().String())
			c.CloseWithError(1, "too many pending connections")
		}
	}
}

func (t *Transport) route(c *quic.Conn) {
	if err := t.routeAuth(c); err != nil {
		t.logger().Warn("incoming quic connection rejected", "remote", c.RemoteAddr().String(), "error", err)
		c.CloseWithError(1, "authorization failed")
	}
}

func (t *Transport) routeAuth(c *quic.Conn) error {
	log := t.logger()
	ctx, cancel := context.WithTimeout(t.ctx, streamTimeout)
	defer cancel()
	stream, err := c.AcceptStream(ctx)
	if err != nil {
		log.Debug("incoming auth stream failed", "remote", c.RemoteAddr().String(), "error", err)
		return err
	}
	if stream.StreamID() != 0 {
		log.Warn("incoming auth stream rejected", "remote", c.RemoteAddr().String(),
			"stream_id", stream.StreamID(), "reason", "expected stream 0")
		return ErrAuth
	}
	stream.SetReadDeadline(time.Now().Add(streamTimeout))
	r := lineReader(stream)
	var req controlMessage
	if err := readJSON(r, &req); err != nil {
		log.Warn("incoming auth message read failed", "remote", c.RemoteAddr().String(), "error", err)
		return err
	}
	stream.SetReadDeadline(time.Time{})
	if req.Type != "auth" {
		log.Warn("incoming auth message rejected", "remote", c.RemoteAddr().String(),
			"type", req.Type, "session_id", req.SessionID)
		return ErrAuth
	}
	state := c.ConnectionState().TLS
	if id, tagged := strings.CutSuffix(state.ServerName, sniSuffix); tagged && id != req.SessionID {
		log.Warn("incoming auth session mismatch", "remote", c.RemoteAddr().String(),
			"sni_session", id, "auth_session", req.SessionID)
		return ErrAuth
	}
	if len(state.PeerCertificates) != 1 {
		log.Warn("incoming auth missing peer certificate", "remote", c.RemoteAddr().String(),
			"certs", len(state.PeerCertificates))
		return ErrPeerIdentity
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	e := t.expected[req.SessionID]
	if e == nil {
		log.Warn("incoming auth for unknown session", "remote", c.RemoteAddr().String(),
			"session_id", req.SessionID)
		return ErrAuth
	}
	if e.used {
		log.Warn("incoming auth for already used session", "remote", c.RemoteAddr().String(),
			"session_id", req.SessionID)
		return ErrAuth
	}
	if err := verifyIdentity(state.PeerCertificates[0], e.peer); err != nil {
		log.Warn("peer identity mismatch", "remote", c.RemoteAddr().String(),
			"session_id", req.SessionID, "role", "host", "reason", "verified certificate does not match signaled peer")
		return ErrAuth
	}
	select {
	case e.result <- handshake{conn: c, stream: stream, reader: r, request: req}:
		e.used = true
		log.Info("incoming quic connection authorized", "remote", c.RemoteAddr().String(),
			"session_id", req.SessionID, "quic_version", c.ConnectionState().Version.String(),
			"tls_version", tlsVersionName(state.Version))
		return nil
	default:
		log.Warn("incoming auth delivery failed", "remote", c.RemoteAddr().String(),
			"session_id", req.SessionID, "reason", "pending session has already failed")
		return fmt.Errorf("%w: pending session has already failed", ErrAuth)
	}
}
