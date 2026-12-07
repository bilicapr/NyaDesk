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
	listeners []*quic.Listener
	ctx       context.Context
	cancel    context.CancelFunc
	wg        sync.WaitGroup
	mu        sync.Mutex
	expected  map[string]*expected
}

func New(ctx context.Context, sockets punch.Sockets, id *device.Identity) (*Transport, error) {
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
		return nil, err
	}
	ctx, cancel := context.WithCancel(ctx)
	t := &Transport{
		sockets: sockets, cert: tls.Certificate{Certificate: [][]byte{der}, PrivateKey: id.Private},
		ctx: ctx, cancel: cancel, expected: make(map[string]*expected),
	}
	for _, socket := range []*punch.Socket{sockets.IPv6, sockets.IPv4} {
		if socket == nil {
			continue
		}
		tlsConfig := t.tlsConfig(true)
		tlsConfig.GetConfigForClient = t.serverConfig
		l, err := socket.Transport.Listen(tlsConfig, quicConfig(true))
		if err != nil {
			t.Close()
			return nil, err
		}
		t.listeners = append(t.listeners, l)
		t.wg.Add(1)
		go t.accept(l)
	}
	return t, nil
}

func (t *Transport) Close() {
	t.cancel()
	for _, l := range t.listeners {
		l.Close()
	}
	t.wg.Wait()
}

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
		InitialStreamReceiveWindow:     512 << 10,
		MaxStreamReceiveWindow:         2 << 20,
		InitialConnectionReceiveWindow: 1 << 20,
		MaxConnectionReceiveWindow:     4 << 20,
	}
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
	none := len(t.expected) == 0
	t.mu.Unlock()
	if (tagged && e == nil) || none {
		return nil, errors.New("no accepted incoming session")
	}
	cfg := t.tlsConfig(true)
	cfg.VerifyPeerCertificate = func(raw [][]byte, _ [][]*x509.Certificate) error {
		if tagged {
			err := checkPin(raw, e.peer)
			if err != nil && errors.Is(err, ErrPeerIdentity) {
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
				return err
			}
			for _, p := range t.expected {
				if verifyIdentity(cert, p.peer) == nil {
					return nil
				}
			}
		}
		return ErrPeerIdentity
	}
	return cfg, nil
}

func (t *Transport) Dial(ctx context.Context, addr netip.AddrPort, id string, peer PeerIdentity) (*quic.Conn, error) {
	cfg := t.tlsConfig(false)
	cfg.ServerName = id + sniSuffix
	// Self-signed peer identities are authenticated by the paired SPKI, including on this client side.
	cfg.InsecureSkipVerify = true
	cfg.VerifyPeerCertificate = func(raw [][]byte, _ [][]*x509.Certificate) error { return checkPin(raw, peer) }
	return t.sockets.For(addr).Transport.Dial(ctx, net.UDPAddrFromAddrPort(addr), cfg, quicConfig(false))
}

// DialPacketConn dials a peer over a custom net.PacketConn (e.g. WebSocket UDP relay)
// using the exact same TLS 1.3 + SPKI pinning and QUIC configuration as direct UDP.
func (t *Transport) DialPacketConn(ctx context.Context, pc net.PacketConn, remote net.Addr, id string, peer PeerIdentity) (*quic.Conn, func(), error) {
	cfg := t.tlsConfig(false)
	cfg.ServerName = id + sniSuffix
	cfg.InsecureSkipVerify = true
	cfg.VerifyPeerCertificate = func(raw [][]byte, _ [][]*x509.Certificate) error { return checkPin(raw, peer) }
	tr := &quic.Transport{Conn: pc}
	conn, err := tr.Dial(ctx, remote, cfg, quicConfig(false))
	if err != nil {
		_ = tr.Close()
		_ = pc.Close()
		return nil, nil, err
	}
	cleanup := func() {
		_ = tr.Close()
		_ = pc.Close()
	}
	return conn, cleanup, nil
}

// AcceptPacketConn accepts a single expected session over a custom net.PacketConn
// (e.g. WebSocket UDP relay) with full TLS 1.3 + SPKI identity pinning and stream 0 auth read.
func (t *Transport) AcceptPacketConn(ctx context.Context, pc net.PacketConn, id string, peer PeerIdentity) (handshake, func(), error) {
	cfg := t.tlsConfig(true)
	cfg.VerifyPeerCertificate = func(raw [][]byte, _ [][]*x509.Certificate) error {
		return checkPin(raw, peer)
	}
	tr := &quic.Transport{Conn: pc}
	l, err := tr.Listen(cfg, quicConfig(true))
	if err != nil {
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
		cleanup()
		return handshake{}, nil, err
	}
	// Stop accepting any additional connections on this single-session relay listener.
	_ = l.Close()
	streamCtx, cancel := context.WithTimeout(ctx, streamTimeout)
	defer cancel()
	stream, err := c.AcceptStream(streamCtx)
	if err != nil {
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, err
	}
	if stream.StreamID() != 0 {
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, ErrAuth
	}
	stream.SetReadDeadline(time.Now().Add(streamTimeout))
	r := lineReader(stream)
	var req controlMessage
	if err := readJSON(r, &req); err != nil {
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, err
	}
	stream.SetReadDeadline(time.Time{})
	if req.Type != "auth" || req.SessionID != id {
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, ErrAuth
	}
	state := c.ConnectionState().TLS
	if len(state.PeerCertificates) != 1 || verifyIdentity(state.PeerCertificates[0], peer) != nil {
		c.CloseWithError(1, "authorization failed")
		cleanup()
		return handshake{}, nil, ErrPeerIdentity
	}
	return handshake{conn: c, stream: stream, reader: r, request: req}, cleanup, nil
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
			return
		}
		select {
		case sem <- struct{}{}:
			t.wg.Add(1)
			go func() { defer t.wg.Done(); defer func() { <-sem }(); t.route(c) }()
		default:
			c.CloseWithError(1, "too many pending connections")
		}
	}
}

func (t *Transport) route(c *quic.Conn) {
	if t.routeAuth(c) != nil {
		c.CloseWithError(1, "authorization failed")
	}
}

func (t *Transport) routeAuth(c *quic.Conn) error {
	ctx, cancel := context.WithTimeout(t.ctx, streamTimeout)
	defer cancel()
	stream, err := c.AcceptStream(ctx)
	if err != nil {
		return err
	}
	if stream.StreamID() != 0 {
		return ErrAuth
	}
	stream.SetReadDeadline(time.Now().Add(streamTimeout))
	r := lineReader(stream)
	var req controlMessage
	if err := readJSON(r, &req); err != nil {
		return err
	}
	stream.SetReadDeadline(time.Time{})
	if req.Type != "auth" {
		return ErrAuth
	}
	state := c.ConnectionState().TLS
	if id, tagged := strings.CutSuffix(state.ServerName, sniSuffix); tagged && id != req.SessionID {
		return ErrAuth
	}
	if len(state.PeerCertificates) != 1 {
		return ErrPeerIdentity
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	e := t.expected[req.SessionID]
	if e == nil || e.used || verifyIdentity(state.PeerCertificates[0], e.peer) != nil {
		return ErrAuth
	}
	select {
	case e.result <- handshake{conn: c, stream: stream, reader: r, request: req}:
		e.used = true
		return nil
	default:
		return fmt.Errorf("%w: pending session has already failed", ErrAuth)
	}
}
