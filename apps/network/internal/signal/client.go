package signal

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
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
	"github.com/coder/websocket/wsjson"
	"nyadesk/net/internal/config"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/relay"
)

// relayCredential carries the configured relay token in an immutable holder so
// readers never need a lock.
type relayCredential struct{ token string }

const maxMessage = 64 << 10

type Candidate struct {
	Addr   string `json:"addr"`
	Family string `json:"family"`
	Type   string `json:"type"`
}

type Payload struct {
	Kind             string      `json:"kind"`
	SessionID        string      `json:"session_id"`
	Candidates       []Candidate `json:"candidates,omitempty"`
	Candidate        *Candidate  `json:"candidate,omitempty"`
	CertFingerprint  string      `json:"cert_fingerprint,omitempty"`
	PasswordRequired *bool       `json:"password_required,omitempty"`
	Reason           string      `json:"reason,omitempty"`
	PairingCode      string      `json:"pairing_code,omitempty"`
	FromName         string      `json:"from_name,omitempty"`
	FromPlatform     string      `json:"from_platform,omitempty"`
	FromPublicIP     string      `json:"from_public_ip,omitempty"`
	VideoCodecs      []string    `json:"video_codecs,omitempty"` // controller decoders in offer; common codecs in answer
}

type Message struct {
	Type     string   `json:"type"`
	Proto    int      `json:"proto,omitempty"`
	To       string   `json:"to,omitempty"`
	From     string   `json:"from,omitempty"`
	DeviceID string   `json:"device_id,omitempty"`
	Payload  *Payload `json:"payload,omitempty"`
	Online   *bool    `json:"online,omitempty"`
	Code     string   `json:"code,omitempty"`
	Message  string   `json:"message,omitempty"`
	Time     int64    `json:"t,omitempty"`
}

type Fault struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *Fault) Error() string { return e.Code + ": " + e.Message }

func ErrorCode(err error) string {
	var fault *Fault
	if errors.As(err, &fault) {
		return fault.Code
	}
	return "SIGNAL_REJECTED"
}

type Pairing struct {
	Code      string `json:"code"`
	ExpiresAt int64  `json:"expires_at"`
}

// CodeAt returns the registered code only while it is still usable.
func (p Pairing) CodeAt(at time.Time) string {
	if p.ExpiresAt <= at.UnixMilli() {
		return ""
	}
	return p.Code
}

type Peer struct {
	DeviceID    string `json:"device_id"`
	Fingerprint string `json:"fingerprint"`
	Online      bool   `json:"online"`
}

type Client struct {
	base      string
	identity  *device.Identity
	http      *http.Client
	log       *slog.Logger
	mu        sync.RWMutex
	conn      *websocket.Conn
	reconnect chan struct{}
	// relay is the explicitly configured cross-origin relay credential. It is
	// stored atomically because settings can change while sessions dial.
	relay atomic.Pointer[relayCredential]

	statsMu        sync.Mutex
	candidateSent  uint64
	candidateBytes uint64
	candidateMaxUs uint64
	candidateSess  string
	candidatePeer  string
	candidateTimer *time.Timer
}

func componentLogger() *slog.Logger { return slog.Default().With("component", "signal") }

func (c *Client) logger() *slog.Logger {
	if c != nil && c.log != nil {
		return c.log
	}
	return componentLogger()
}

func signalHost(raw string) string {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return raw
	}
	return u.Scheme + "://" + u.Host
}

func tokenPrefix(token string) string {
	if len(token) <= 4 {
		return ""
	}
	return token[:4]
}

func bodyPrefix(b []byte) string {
	if len(b) > 200 {
		return string(b[:200])
	}
	return string(b)
}

func New(server string, identity *device.Identity, logs ...*slog.Logger) *Client {
	log := componentLogger()
	if len(logs) > 0 && logs[0] != nil {
		log = logs[0].With("component", "signal")
	}
	dialer := &net.Dialer{
		Timeout:       4 * time.Second,
		KeepAlive:     30 * time.Second,
		FallbackDelay: 150 * time.Millisecond,
	}
	transport := &http.Transport{
		DialContext:         dialer.DialContext,
		MaxIdleConnsPerHost: 4,
		IdleConnTimeout:     60 * time.Second,
		TLSHandshakeTimeout: 4 * time.Second,
		ForceAttemptHTTP2:   false, // Keep HTTP/1.1 pool warm for register + WS dial
		DisableCompression:  true,
	}
	return &Client{
		base: strings.TrimRight(server, "/"), identity: identity, log: log,
		reconnect: make(chan struct{}, 1),
		http: &http.Client{
			Transport:     transport,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
	}
}

// ReconnectNow forces the active WebSocket (if any) to reconnect immediately
// (e.g. after detecting a local network interface change).
func (c *Client) ReconnectNow() {
	select {
	case c.reconnect <- struct{}{}:
	default:
	}
}

// SetRelayToken installs the explicitly configured relay credential
// (settings relay_token). It only ever reaches a relay whose origin differs from
// the signaling origin; the signaling device token is never sent there. Safe to
// call while sessions are dialing.
func (c *Client) SetRelayToken(token string) {
	if c == nil {
		return
	}
	if token == "" {
		c.relay.Store(nil)
		return
	}
	c.relay.Store(&relayCredential{token: token})
}

func (c *Client) relayToken() string {
	if cred := c.relay.Load(); cred != nil {
		return cred.token
	}
	return ""
}

// DialRelay opens an authenticated WebSocket binary relay PacketConn for symmetric NAT fallback.
//
// The signaling device token is reused only when the relay shares the signaling
// origin (scheme+host+port, normalized). A cross-origin relay requires the
// explicitly configured relay token and is refused otherwise, so a device token
// is never presented to a server outside the trust domain that issued it.
func (c *Client) DialRelay(ctx context.Context, relayBaseURL, sessionID, role, peerID string) (*relay.PacketConn, net.Addr, error) {
	base := strings.TrimRight(relayBaseURL, "/")
	if base == "" {
		base = c.base
	}
	auth := relay.Auth{Scope: base, Source: relay.CredentialRelayToken, Token: c.relayToken()}
	if config.SameOrigin(base, c.base) {
		auth = relay.Auth{Scope: c.base, Source: relay.CredentialDeviceToken, Token: c.identity.Token(c.base)}
		if auth.Token == "" {
			c.logger().Warn("relay dial rejected", "session_id", sessionID, "role", role,
				"reason", "device is not registered (empty token)", "relay_origin", signalHost(base))
			return nil, nil, &Fault{"TOKEN_INVALID", "device is not registered"}
		}
	}
	if auth.Token == "" {
		c.logger().Warn("relay dial rejected", "session_id", sessionID, "role", role,
			"reason", "cross-origin relay requires relay_token",
			"relay_origin", signalHost(base), "signaling_origin", signalHost(c.base))
		return nil, nil, &Fault{"RELAY_CREDENTIAL_REQUIRED", "relay " + signalHost(base) +
			" is not the signaling origin " + signalHost(c.base) +
			"; set relay_token to authorize a cross-origin relay"}
	}
	c.logger().Info("relay dial requested", "session_id", sessionID, "role", role, "peer", peerID,
		"relay_host", signalHost(base), "signaling_host", signalHost(c.base),
		"credential_source", auth.Source, "token_prefix", tokenPrefix(auth.Token), "token_len", len(auth.Token))
	return relay.DialAuth(ctx, c.http, base, auth, sessionID, role, peerID, c.logger())
}

func (c *Client) Connected() bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.conn != nil
}

func (c *Client) post(ctx context.Context, path, token string, body, out any) error {
	log := c.logger()
	start := time.Now()
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	data, err := json.Marshal(body)
	if err != nil {
		log.Warn("signaling request encode failed", "path", path, "error", err)
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.base+path, bytes.NewReader(data))
	if err != nil {
		log.Warn("signaling request build failed", "path", path, "error", err)
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		log.Warn("signaling http request failed", "path", path, "host", signalHost(c.base),
			"request_bytes", len(data), "elapsed_ms", time.Since(start).Milliseconds(), "error", err)
		return err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, maxMessage+1))
	if err != nil {
		log.Warn("signaling http response read failed", "path", path, "status", resp.StatusCode,
			"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
		return err
	}
	if len(b) > maxMessage {
		log.Warn("signaling http response too large", "path", path, "status", resp.StatusCode,
			"bytes", len(b))
		return errors.New("signaling HTTP response too large")
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		log.Warn("signaling http error", "path", path, "status", resp.StatusCode,
			"host", signalHost(c.base), "body_prefix", bodyPrefix(b),
			"elapsed_ms", time.Since(start).Milliseconds())
		var fault Fault
		var nested struct {
			Error Fault `json:"error"`
		}
		if json.Unmarshal(b, &fault) == nil && fault.Code != "" {
			return &fault
		}
		if json.Unmarshal(b, &nested) == nil && nested.Error.Code != "" {
			return &nested.Error
		}
		code := "SIGNAL_REJECTED"
		if token != "" && resp.StatusCode == http.StatusUnauthorized {
			code = "TOKEN_INVALID"
		}
		if resp.StatusCode == http.StatusTooManyRequests {
			code = "RATE_LIMITED"
		}
		return &Fault{code, fmt.Sprintf("signaling HTTP status %d", resp.StatusCode)}
	}
	log.Debug("signaling http request", "path", path, "status", resp.StatusCode,
		"request_bytes", len(data), "response_bytes", len(b),
		"elapsed_ms", time.Since(start).Milliseconds())
	return json.Unmarshal(b, out)
}

func (c *Client) register(ctx context.Context, name, platform string) (string, error) {
	var challenge struct {
		Challenge string `json:"challenge_b64"`
	}
	err := c.post(ctx, "/v1/devices/begin", "", map[string]string{
		"device_id": c.identity.ID, "pubkey_b64": base64.StdEncoding.EncodeToString(c.identity.Public),
	}, &challenge)
	if err != nil {
		return "", err
	}
	if challenge.Challenge == "" {
		return "", errors.New("signaling challenge missing")
	}
	msg := "NyaDesk-register:" + c.identity.ID + ":" + challenge.Challenge
	sig := ed25519.Sign(c.identity.Private, []byte(msg))
	var response struct {
		Token string `json:"device_token"`
		ID    string `json:"device_id"`
	}
	err = c.post(ctx, "/v1/devices/complete", "", map[string]string{
		"device_id": c.identity.ID, "challenge_b64": challenge.Challenge, "signature_b64": base64.StdEncoding.EncodeToString(sig),
		"name": name, "platform": platform,
	}, &response)
	if err != nil {
		return "", err
	}
	if response.ID != c.identity.ID || response.Token == "" {
		return "", errors.New("invalid registration response")
	}
	if err := c.identity.SaveToken(c.base, response.Token); err != nil {
		return "", err
	}
	return response.Token, nil
}

func (c *Client) authorized(ctx context.Context, path string, body, response any) error {
	token := c.identity.Token(c.base)
	if token == "" {
		return &Fault{"TOKEN_INVALID", "device is not registered"}
	}
	return c.post(ctx, path, token, body, response)
}

// PairingRequest carries the optional knobs the refresh policy needs: a longer
// lifetime for slow rotation intervals and a fixed custom code.
type PairingRequest struct {
	TTLMs int64  `json:"ttl_ms,omitempty"`
	Code  string `json:"code,omitempty"`
	Renew bool   `json:"renew,omitempty"`
}

func (c *Client) CreatePairing(ctx context.Context) (Pairing, error) {
	return c.CreatePairingOpts(ctx, PairingRequest{})
}

func (c *Client) CreatePairingOpts(ctx context.Context, req PairingRequest) (Pairing, error) {
	var result Pairing
	err := c.authorized(ctx, "/v1/pairings", req, &result)
	if err == nil && req.Code != "" && result.Code != req.Code {
		return Pairing{}, errors.New("signaling returned a different pairing code")
	}
	return result, err
}

func (c *Client) LookupPairing(ctx context.Context, code string) (Peer, error) {
	var result Peer
	err := c.authorized(ctx, "/v1/pairings/lookup", map[string]string{"code": code}, &result)
	if err == nil && (!device.ValidID(result.DeviceID) || !device.ValidFingerprint(result.Fingerprint)) {
		err = errors.New("invalid pairing identity in signaling response")
	}
	return result, err
}

func (c *Client) Revoke(ctx context.Context) error {
	var result struct {
		OK bool `json:"ok"`
	}
	if err := c.authorized(ctx, "/v1/token/revoke", struct{}{}, &result); err != nil {
		return err
	}
	if !result.OK {
		return errors.New("signaling did not acknowledge revocation")
	}
	return c.identity.SaveToken(c.base, "")
}

func (c *Client) Send(ctx context.Context, to string, payload Payload) error {
	start := time.Now()
	c.mu.RLock()
	conn := c.conn
	c.mu.RUnlock()
	if conn == nil {
		c.logger().Warn("signal send failed", "kind", payload.Kind, "session_id", payload.SessionID,
			"peer", to, "reason", "signaling WebSocket is disconnected")
		return &Fault{"DEVICE_OFFLINE", "signaling WebSocket is disconnected"}
	}
	msg := Message{Type: "signal", To: to, Payload: &payload}
	data, _ := json.Marshal(msg)
	err := writeWS(ctx, conn, msg)
	elapsed := time.Since(start)
	if payload.Kind == "candidate" {
		c.recordCandidateSend(payload.SessionID, to, len(data), elapsed, err)
		return err
	}
	if err != nil {
		c.logger().Warn("signal send failed", "kind", payload.Kind, "session_id", payload.SessionID,
			"peer", to, "bytes", len(data), "elapsed_ms", elapsed.Milliseconds(), "error", err)
	} else {
		c.logger().Info("signal sent", "kind", payload.Kind, "session_id", payload.SessionID,
			"peer", to, "bytes", len(data), "candidates", len(payload.Candidates),
			"elapsed_ms", elapsed.Milliseconds())
	}
	return err
}

// recordCandidateSend aggregates trickled ICE candidates (the only high-rate
// signaling payload) into one line per second instead of one line per candidate.
// A deferred one-shot timer guarantees the window is reported even when only a
// single candidate is sent.
func (c *Client) recordCandidateSend(sessionID, peer string, bytes int, elapsed time.Duration, err error) {
	log := c.logger()
	log.Debug("candidate sent", "session_id", sessionID, "peer", peer, "bytes", bytes,
		"elapsed_ms", elapsed.Milliseconds(), "error", err)
	c.statsMu.Lock()
	c.candidateSent++
	c.candidateBytes += uint64(bytes)
	us := uint64(elapsed.Microseconds())
	if us > c.candidateMaxUs {
		c.candidateMaxUs = us
	}
	c.candidateSess, c.candidatePeer = sessionID, peer
	if c.candidateTimer == nil {
		c.candidateTimer = time.AfterFunc(time.Second, c.flushCandidateStats)
	}
	c.statsMu.Unlock()
}

func (c *Client) flushCandidateStats() {
	c.statsMu.Lock()
	sent, total, maxUs := c.candidateSent, c.candidateBytes, c.candidateMaxUs
	sessionID, peer := c.candidateSess, c.candidatePeer
	c.candidateSent, c.candidateBytes, c.candidateMaxUs = 0, 0, 0
	c.candidateTimer = nil
	c.statsMu.Unlock()
	if sent == 0 {
		return
	}
	c.logger().Info("signal candidates sent", "count", sent, "bytes", total,
		"session_id", sessionID, "peer", peer, "max_ms", float64(maxUs)/1000.0)
}

// hibernationPing matches NyaDesk_SERVER's Cloudflare DO WebSocketRequestResponsePair
// exact literal '{"type":"ping","t":0}' so heartbeats never wake a hibernated DeviceDO.
type hibernationPing struct {
	Type string `json:"type"`
	Time int64  `json:"t"`
}

func writeWS(ctx context.Context, conn *websocket.Conn, m any) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return wsjson.Write(ctx, conn, m)
}

var reconnectBackoff = []time.Duration{
	300 * time.Millisecond,
	1 * time.Second,
	2 * time.Second,
	5 * time.Second,
}

// reconnectStableAfter is how long a WebSocket must have stayed usable before
// it resets the reconnect backoff. A server that accepts the socket and then
// closes it immediately (or any flapping endpoint) must not be able to force
// 300ms hot reconnects, so the reset happens only after a genuinely
// established connection.
const reconnectStableAfter = 30 * time.Second

func reconnectDelay(attempt int) time.Duration {
	if attempt < 0 {
		attempt = 0
	}
	if attempt >= len(reconnectBackoff) {
		return reconnectBackoff[len(reconnectBackoff)-1]
	}
	return reconnectBackoff[attempt]
}

// Run owns the current WebSocket and reconnects until the context is canceled.
func (c *Client) Run(ctx context.Context, name, platform string, received func(Message), status func(bool, error)) {
	log := c.logger()
	attempt := 0
	first := true
	for ctx.Err() == nil {
		token := c.identity.Token(c.base)
		cold := first && token != ""
		first = false
		var err error
		if token == "" {
			log.Info("signaling registration starting", "host", signalHost(c.base),
				"device_id", c.identity.ID, "name", name, "platform", platform)
			token, err = c.register(ctx, name, platform)
			if err != nil {
				log.Warn("signaling registration failed", "host", signalHost(c.base), "error", err)
			}
		} else {
			log.Debug("signaling token present", "host", signalHost(c.base),
				"token_prefix", tokenPrefix(token), "token_len", len(token))
		}
		if err == nil {
			var connectedFor time.Duration
			connectedFor, err = c.connection(ctx, token, cold, received, status)
			if connectedFor >= reconnectStableAfter {
				attempt = 0
			}
		}
		if ctx.Err() != nil {
			return
		}
		if err != nil {
			log.Warn("signaling connection ended", "host", signalHost(c.base), "attempt", attempt,
				"close_code", int(websocket.CloseStatus(err)), "error", err)
		}
		if ErrorCode(err) == "TOKEN_INVALID" {
			if persistErr := c.identity.SaveToken(c.base, ""); persistErr != nil {
				err = persistErr
			}
		}
		status(false, err)
		delay := reconnectDelay(attempt)
		attempt++
		log.Info("signaling reconnect scheduled", "host", signalHost(c.base), "attempt", attempt,
			"delay_ms", delay.Milliseconds())
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
	}
}

// connection runs one WebSocket session and returns how long it stayed usable.
// A zero duration means the handshake never completed, so the caller keeps its
// current reconnect backoff.
func (c *Client) connection(ctx context.Context, token string, cold bool, received func(Message), status func(bool, error)) (time.Duration, error) {
	log := c.logger()
	start := time.Now()
	helloCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	log.Info("signaling websocket dialing", "host", signalHost(c.base),
		"token_prefix", tokenPrefix(token), "token_len", len(token))
	// Only shorten a stalled cold TLS handshake. Registration and retries
	// keep the shared pool and its full timeout.
	hc := c.http
	if tr, ok := hc.Transport.(*http.Transport); cold && ok && tr.TLSHandshakeTimeout > 2500*time.Millisecond && strings.HasPrefix(c.base, "https://") {
		transport := tr.Clone()
		transport.TLSHandshakeTimeout = 2500 * time.Millisecond
		defer transport.CloseIdleConnections()
		copyClient := *hc
		copyClient.Transport = transport
		hc = &copyClient
	}
	conn, resp, err := websocket.Dial(helloCtx, c.base+"/v1/ws", &websocket.DialOptions{
		HTTPClient: hc, HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}},
	})
	if err != nil {
		status := 0
		if resp != nil {
			status = resp.StatusCode
		}
		log.Warn("signaling websocket dial failed", "host", signalHost(c.base), "status", status,
			"elapsed_ms", time.Since(start).Milliseconds(),
			"close_code", int(websocket.CloseStatus(err)), "error", err)
		if resp != nil && resp.StatusCode == http.StatusUnauthorized {
			return 0, &Fault{"TOKEN_INVALID", "WebSocket token rejected"}
		}
		return 0, err
	}
	upgradedAt := time.Now()
	defer conn.CloseNow()
	conn.SetReadLimit(maxMessage)
	if err := writeWS(helloCtx, conn, Message{Type: "hello", Proto: 1}); err != nil {
		log.Warn("signaling hello send failed", "host", signalHost(c.base), "error", err)
		return 0, err
	}
	var hello Message
	if err := wsjson.Read(helloCtx, conn, &hello); err != nil {
		log.Warn("signaling hello read failed", "host", signalHost(c.base), "error", err)
		return 0, err
	}
	cancel()
	if hello.Type == "error" {
		log.Warn("signaling hello rejected", "host", signalHost(c.base), "code", hello.Code,
			"error", hello.Message)
		return 0, &Fault{hello.Code, hello.Message}
	}
	if hello.Type != "hello_ok" || hello.Proto != 1 || hello.DeviceID != c.identity.ID {
		log.Warn("signaling hello unexpected", "host", signalHost(c.base), "type", hello.Type,
			"proto", hello.Proto, "device_matches", hello.DeviceID == c.identity.ID)
		return 0, &Fault{"PROTO_UNSUPPORTED", "unexpected signaling hello reply"}
	}
	connectedAt := time.Now()
	c.mu.Lock()
	c.conn = conn
	c.mu.Unlock()
	log.Info("signaling websocket connected", "host", signalHost(c.base),
		"device_id", c.identity.ID, "proto", hello.Proto,
		"upgrade_ms", upgradedAt.Sub(start).Milliseconds(),
		"hello_ms", connectedAt.Sub(upgradedAt).Milliseconds(),
		"dial_elapsed_ms", connectedAt.Sub(start).Milliseconds())
	defer func() { c.mu.Lock(); c.conn = nil; c.mu.Unlock() }()
	status(true, nil)

	// Set a read timeout from the heartbeat. Other messages cannot mask a missing pong.
	type readResult struct {
		msg Message
		err error
	}
	runCtx, stop := context.WithCancel(ctx)
	defer stop()
	incoming := make(chan readResult)
	go func() {
		for {
			var msg Message
			err := wsjson.Read(runCtx, conn, &msg)
			select {
			case incoming <- readResult{msg, err}:
			case <-runCtx.Done():
				return
			}
			if err != nil {
				return
			}
		}
	}()
	// Candidate messages are the only high-rate signaling payload; aggregate
	// them per second. Everything else is low-rate and logged individually.
	var rxCandidates, rxCandidateBytes int
	rxLast := time.Now()
	rxSession, rxPeer := "", ""
	flushRx := func() {
		if rxCandidates == 0 {
			return
		}
		now := time.Now()
		log.Info("signal candidates received", "count", rxCandidates, "bytes", rxCandidateBytes,
			"session_id", rxSession, "peer", rxPeer,
			"interval_ms", now.Sub(rxLast).Milliseconds())
		rxCandidates, rxCandidateBytes = 0, 0
		rxLast = now
	}
	defer flushRx()
	rxLog := func(msg Message, size int) {
		if msg.Type == "signal" && msg.Payload != nil && msg.Payload.Kind == "candidate" {
			log.Debug("candidate received", "session_id", msg.Payload.SessionID, "peer", msg.From,
				"addr", msg.Payload.Candidate, "bytes", size)
			rxCandidates++
			rxCandidateBytes += size
			if msg.Payload.SessionID != "" {
				rxSession = msg.Payload.SessionID
			}
			rxPeer = msg.From
			if now := time.Now(); now.Sub(rxLast) >= time.Second {
				flushRx()
			}
			return
		}
		attrs := []any{"type", msg.Type, "from", msg.From, "bytes", size}
		if msg.Payload != nil {
			attrs = append(attrs, "kind", msg.Payload.Kind, "session_id", msg.Payload.SessionID,
				"candidates", len(msg.Payload.Candidates), "has_candidate", msg.Payload.Candidate != nil)
		}
		if msg.Type == "error" {
			attrs = append(attrs, "code", msg.Code, "error", msg.Message)
		}
		if msg.Type == "peer_online" {
			attrs = append(attrs, "device_id", msg.DeviceID, "online", msg.Online)
		}
		log.Info("signal received", attrs...)
	}
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	var pongTimer *time.Timer
	var pongTimeout <-chan time.Time
	defer func() {
		if pongTimer != nil {
			pongTimer.Stop()
		}
	}()
	pongPending := false
	var pingSentAt time.Time
	for {
		select {
		case <-ctx.Done():
			log.Debug("signaling connection stopped", "reason", "context done")
			return time.Since(connectedAt), ctx.Err()
		case <-c.reconnect:
			log.Info("signaling connection stopped", "reason", "network changed; reconnecting")
			return time.Since(connectedAt), errors.New("network changed; reconnecting signaling")
		case <-pongTimeout:
			log.Warn("signaling pong timed out", "since_ping_ms", time.Since(pingSentAt).Milliseconds())
			return time.Since(connectedAt), errors.New("signaling pong timed out")
		case <-ticker.C:
			flushRx()
			if pongPending {
				log.Warn("signaling pong timed out", "since_ping_ms", time.Since(pingSentAt).Milliseconds())
				return time.Since(connectedAt), errors.New("signaling pong timed out")
			}
			// Send exact '{"type":"ping","t":0}' so Cloudflare DO hibernation auto-responds.
			if err := writeWS(ctx, conn, hibernationPing{Type: "ping", Time: 0}); err != nil {
				log.Warn("signaling ping send failed", "error", err)
				return time.Since(connectedAt), err
			}
			pongPending = true
			pingSentAt = time.Now()
			log.Debug("signaling ping sent", "session_age_ms", time.Since(start).Milliseconds())
			pongTimer = time.NewTimer(5 * time.Second)
			pongTimeout = pongTimer.C
		case result := <-incoming:
			if result.err != nil {
				log.Warn("signaling read failed", "error", result.err,
					"close_code", int(websocket.CloseStatus(result.err)))
				return time.Since(connectedAt), result.err
			}
			msg := result.msg
			if msg.Type == "error" && msg.Code == "TOKEN_INVALID" {
				log.Warn("signaling token invalid", "code", msg.Code, "error", msg.Message)
				return time.Since(connectedAt), &Fault{msg.Code, msg.Message}
			}
			if msg.Type == "pong" {
				wasPending := pongPending
				pongPending = false
				if pongTimer != nil {
					pongTimer.Stop()
					pongTimer = nil
					pongTimeout = nil
				}
				if wasPending {
					log.Debug("signaling pong received", "rtt_ms", time.Since(pingSentAt).Milliseconds())
				} else {
					log.Debug("signaling pong received", "unsolicited", true)
				}
				continue
			}
			size, _ := json.Marshal(msg)
			rxLog(msg, len(size))
			received(msg)
		}
	}
}
