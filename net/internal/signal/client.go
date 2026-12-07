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
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/relay"
)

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

type Peer struct {
	DeviceID    string `json:"device_id"`
	Fingerprint string `json:"fingerprint"`
	Online      bool   `json:"online"`
}

type Client struct {
	base      string
	identity  *device.Identity
	http      *http.Client
	mu        sync.RWMutex
	conn      *websocket.Conn
	reconnect chan struct{}
}

func New(server string, identity *device.Identity) *Client {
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
		base: strings.TrimRight(server, "/"), identity: identity,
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

// DialRelay opens an authenticated WebSocket binary relay PacketConn for symmetric NAT fallback.
func (c *Client) DialRelay(ctx context.Context, relayBaseURL, sessionID, role, peerID string) (*relay.PacketConn, net.Addr, error) {
	token := c.identity.Token(c.base)
	if token == "" {
		return nil, nil, &Fault{"TOKEN_INVALID", "device is not registered"}
	}
	base := strings.TrimRight(relayBaseURL, "/")
	if base == "" {
		base = c.base
	}
	return relay.Dial(ctx, c.http, base, token, sessionID, role, peerID)
}

func (c *Client) Connected() bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.conn != nil
}

func (c *Client) post(ctx context.Context, path, token string, body, out any) error {
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	data, err := json.Marshal(body)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.base+path, bytes.NewReader(data))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, maxMessage+1))
	if err != nil {
		return err
	}
	if len(b) > maxMessage {
		return errors.New("signaling HTTP response too large")
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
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
	c.mu.RLock()
	conn := c.conn
	c.mu.RUnlock()
	if conn == nil {
		return &Fault{"DEVICE_OFFLINE", "signaling WebSocket is disconnected"}
	}
	return writeWS(ctx, conn, Message{Type: "signal", To: to, Payload: &payload})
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
	attempt := 0
	for ctx.Err() == nil {
		token := c.identity.Token(c.base)
		var err error
		if token == "" {
			token, err = c.register(ctx, name, platform)
		}
		if err == nil {
			var connected bool
			connected, err = c.connection(ctx, token, received, status)
			if connected {
				attempt = 0
			}
		}
		if ctx.Err() != nil {
			return
		}
		if ErrorCode(err) == "TOKEN_INVALID" {
			if persistErr := c.identity.SaveToken(c.base, ""); persistErr != nil {
				err = persistErr
			}
		}
		status(false, err)
		delay := reconnectDelay(attempt)
		attempt++
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
	}
}

func (c *Client) connection(ctx context.Context, token string, received func(Message), status func(bool, error)) (bool, error) {
	helloCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	conn, resp, err := websocket.Dial(helloCtx, c.base+"/v1/ws", &websocket.DialOptions{
		HTTPClient: c.http, HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}},
	})
	if err != nil {
		if resp != nil && resp.StatusCode == http.StatusUnauthorized {
			return false, &Fault{"TOKEN_INVALID", "WebSocket token rejected"}
		}
		return false, err
	}
	defer conn.CloseNow()
	conn.SetReadLimit(maxMessage)
	if err := writeWS(helloCtx, conn, Message{Type: "hello", Proto: 1}); err != nil {
		return false, err
	}
	var hello Message
	if err := wsjson.Read(helloCtx, conn, &hello); err != nil {
		return false, err
	}
	cancel()
	if hello.Type == "error" {
		return false, &Fault{hello.Code, hello.Message}
	}
	if hello.Type != "hello_ok" || hello.Proto != 1 || hello.DeviceID != c.identity.ID {
		return false, &Fault{"PROTO_UNSUPPORTED", "unexpected signaling hello reply"}
	}
	c.mu.Lock()
	c.conn = conn
	c.mu.Unlock()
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
	for {
		select {
		case <-ctx.Done():
			return true, ctx.Err()
		case <-c.reconnect:
			return true, errors.New("network changed; reconnecting signaling")
		case <-pongTimeout:
			return true, errors.New("signaling pong timed out")
		case <-ticker.C:
			if pongPending {
				return true, errors.New("signaling pong timed out")
			}
			// Send exact '{"type":"ping","t":0}' so Cloudflare DO hibernation auto-responds.
			if err := writeWS(ctx, conn, hibernationPing{Type: "ping", Time: 0}); err != nil {
				return true, err
			}
			pongPending = true
			pongTimer = time.NewTimer(5 * time.Second)
			pongTimeout = pongTimer.C
		case result := <-incoming:
			if result.err != nil {
				return true, result.err
			}
			msg := result.msg
			if msg.Type == "error" && msg.Code == "TOKEN_INVALID" {
				return true, &Fault{msg.Code, msg.Message}
			}
			if msg.Type == "pong" {
				pongPending = false
				if pongTimer != nil {
					pongTimer.Stop()
					pongTimer = nil
					pongTimeout = nil
				}
				continue
			}
			received(msg)
		}
	}
}
