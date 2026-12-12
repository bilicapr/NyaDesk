package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/signal"
)

// mockSignal is process-local and is served only by httptest's loopback listener.
type mockSignal struct {
	mu         sync.Mutex
	challenges map[string]challenge
	tokens     map[string]string
	peers      map[string]signal.Peer
	codes      map[string]pairingCode
	sockets    map[string]*websocket.Conn
	relays     map[string]map[string]*websocket.Conn
}

type challenge struct {
	pub     ed25519.PublicKey
	value   string
	expires time.Time
}

type pairingCode struct {
	owner   string
	expires time.Time
}

func newMockSignal() *mockSignal {
	return &mockSignal{
		challenges: make(map[string]challenge), tokens: make(map[string]string), peers: make(map[string]signal.Peer),
		codes: make(map[string]pairingCode), sockets: make(map[string]*websocket.Conn),
		relays: make(map[string]map[string]*websocket.Conn),
	}
}

func randomString(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return base64.StdEncoding.EncodeToString(b)
}

func mockReply(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(value)
}

func mockError(w http.ResponseWriter, status int, code string) {
	mockReply(w, status, &signal.Fault{Code: code, Message: code})
}

func (m *mockSignal) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodGet && r.URL.Path == "/v1/health" {
		mockReply(w, 200, map[string]any{"ok": true, "version": "mock"})
		return
	}
	token := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if r.Method == http.MethodGet && r.URL.Path == "/v1/ws" {
		m.ws(w, r, token)
		return
	}
	if r.Method == http.MethodGet && r.URL.Path == "/v1/relay" {
		m.relayWS(w, r, token)
		return
	}
	if r.Method != http.MethodPost {
		mockError(w, 405, "NOT_SUPPORTED")
		return
	}
	var p struct {
		DeviceID  string `json:"device_id"`
		PubKey    string `json:"pubkey_b64"`
		Challenge string `json:"challenge_b64"`
		Signature string `json:"signature_b64"`
		Code      string `json:"code"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&p); err != nil {
		mockError(w, 400, "SIGNAL_REJECTED")
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	now := time.Now()
	id := m.tokens[token]
	switch r.URL.Path {
	case "/v1/devices/begin":
		pub, err := base64.StdEncoding.DecodeString(p.PubKey)
		if err != nil || len(pub) != ed25519.PublicKeySize || device.ID(pub) != p.DeviceID {
			mockError(w, 400, "AUTH_FAILED")
			return
		}
		c := challenge{pub: pub, value: randomString(32), expires: now.Add(5 * time.Minute)}
		m.challenges[p.DeviceID] = c
		mockReply(w, 200, map[string]any{"challenge_b64": c.value, "expires_at": c.expires.UnixMilli()})
	case "/v1/devices/complete":
		c, ok := m.challenges[p.DeviceID]
		sig, err := base64.StdEncoding.DecodeString(p.Signature)
		if !ok || err != nil || now.After(c.expires) || p.Challenge != c.value || !ed25519.Verify(c.pub, []byte("NyaDesk-register:"+p.DeviceID+":"+c.value), sig) {
			mockError(w, 401, "AUTH_FAILED")
			return
		}
		delete(m.challenges, p.DeviceID)
		if peer, exists := m.peers[p.DeviceID]; exists && peer.Fingerprint != device.Fingerprint(c.pub) {
			mockError(w, 409, "AUTH_FAILED")
			return
		}
		token := randomString(32)
		m.tokens[token] = p.DeviceID
		m.peers[p.DeviceID] = signal.Peer{DeviceID: p.DeviceID, Fingerprint: device.Fingerprint(c.pub)}
		mockReply(w, 200, map[string]string{"device_token": token, "device_id": p.DeviceID})
	case "/v1/pairings", "/v1/pairings/lookup", "/v1/token/revoke":
		if id == "" {
			mockError(w, 401, "TOKEN_INVALID")
			return
		}
		switch r.URL.Path {
		case "/v1/pairings":
			for {
				n, err := rand.Int(rand.Reader, big.NewInt(1000000))
				if err != nil {
					mockError(w, 500, "SIGNAL_REJECTED")
					return
				}
				code := fmt.Sprintf("%06d", n.Int64())
				if old, exists := m.codes[code]; exists && now.Before(old.expires) {
					continue
				}
				c := pairingCode{id, now.Add(5 * time.Minute)}
				m.codes[code] = c
				mockReply(w, 200, signal.Pairing{Code: code, ExpiresAt: c.expires.UnixMilli()})
				break
			}
		case "/v1/pairings/lookup":
			c, ok := m.codes[p.Code]
			delete(m.codes, p.Code)
			if !ok {
				mockError(w, 404, "PAIR_CODE_INVALID")
				return
			}
			if now.After(c.expires) {
				mockError(w, 410, "PAIR_CODE_EXPIRED")
				return
			}
			p := m.peers[c.owner]
			p.Online = m.sockets[c.owner] != nil
			mockReply(w, 200, p)
		case "/v1/token/revoke":
			delete(m.tokens, token)
			if ws := m.sockets[id]; ws != nil {
				ws.CloseNow()
			}
			mockReply(w, 200, map[string]bool{"ok": true})
		}
	default:
		mockError(w, 404, "NOT_SUPPORTED")
	}
}

func (m *mockSignal) ws(w http.ResponseWriter, r *http.Request, token string) {
	m.mu.Lock()
	id := m.tokens[token]
	m.mu.Unlock()
	if id == "" {
		mockError(w, 401, "TOKEN_INVALID")
		return
	}
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer conn.CloseNow()
	conn.SetReadLimit(64 << 10)
	ctx := r.Context()
	var hello signal.Message
	if err := wsjson.Read(ctx, conn, &hello); err != nil {
		return
	}
	if hello.Type != "hello" || hello.Proto != 1 {
		_ = mockSend(ctx, conn, signal.Message{Type: "error", Code: "PROTO_UNSUPPORTED"})
		return
	}
	m.mu.Lock()
	if previous := m.sockets[id]; previous != nil {
		previous.CloseNow()
	}
	m.sockets[id] = conn
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		if m.sockets[id] == conn {
			delete(m.sockets, id)
		}
		m.mu.Unlock()
	}()
	if err := mockSend(ctx, conn, signal.Message{Type: "hello_ok", Proto: 1, DeviceID: id}); err != nil {
		return
	}
	for {
		var msg signal.Message
		if err := wsjson.Read(ctx, conn, &msg); err != nil {
			return
		}
		switch msg.Type {
		case "ping":
			if err := mockSend(ctx, conn, signal.Message{Type: "pong", Time: msg.Time}); err != nil {
				return
			}
		case "signal":
			m.mu.Lock()
			to := m.sockets[msg.To]
			m.mu.Unlock()
			if !mockPayload(msg.Payload) || !device.ValidID(msg.To) || msg.To == id {
				if err := mockSend(ctx, conn, signal.Message{Type: "error", Code: "SIGNAL_REJECTED"}); err != nil {
					return
				}
				continue
			}
			// Keep both child processes on loopback even when the machine has other interfaces.
			if msg.Payload.Kind == "offer" || msg.Payload.Kind == "answer" {
				loopback := make([]signal.Candidate, 0, len(msg.Payload.Candidates))
				for _, candidate := range msg.Payload.Candidates {
					addr, err := netip.ParseAddrPort(candidate.Addr)
					if err == nil && addr.Addr().IsLoopback() {
						loopback = append(loopback, candidate)
					}
				}
				msg.Payload.Candidates = loopback
			}
			if to == nil || mockSend(ctx, to, signal.Message{Type: "signal", From: id, Payload: msg.Payload}) != nil {
				if err := mockSend(ctx, conn, signal.Message{Type: "error", Code: "DEVICE_OFFLINE"}); err != nil {
					return
				}
			}
		}
	}
}

func mockPayload(p *signal.Payload) bool {
	if p == nil || p.SessionID == "" {
		return false
	}
	switch p.Kind {
	case "offer", "answer":
		return p.Candidates != nil && device.ValidFingerprint(p.CertFingerprint) && (p.Kind == "answer" || p.PasswordRequired != nil)
	case "candidate":
		return p.Candidate != nil
	case "relay":
		return true
	case "reject":
		return p.Reason != ""
	default:
		return false
	}
}

func (m *mockSignal) relayWS(w http.ResponseWriter, r *http.Request, token string) {
	m.mu.Lock()
	id := m.tokens[token]
	m.mu.Unlock()
	if id == "" {
		mockError(w, 401, "TOKEN_INVALID")
		return
	}
	sid := r.URL.Query().Get("session_id")
	role := r.URL.Query().Get("role")
	if sid == "" || (role != "client" && role != "host") {
		mockError(w, 400, "SIGNAL_REJECTED")
		return
	}
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer conn.CloseNow()
	conn.SetReadLimit(4096)
	m.mu.Lock()
	if m.relays[sid] == nil {
		m.relays[sid] = make(map[string]*websocket.Conn)
	}
	m.relays[sid][role] = conn
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		if room := m.relays[sid]; room != nil {
			if room[role] == conn {
				delete(room, role)
			}
			if len(room) == 0 {
				delete(m.relays, sid)
			}
		}
		m.mu.Unlock()
	}()
	peerRole := "host"
	if role == "host" {
		peerRole = "client"
	}
	ctx := r.Context()
	for {
		typ, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		if typ != websocket.MessageBinary {
			continue
		}
		m.mu.Lock()
		dst := m.relays[sid][peerRole]
		m.mu.Unlock()
		if dst != nil {
			wctx, cancel := context.WithTimeout(ctx, 2*time.Second)
			_ = dst.Write(wctx, websocket.MessageBinary, data)
			cancel()
		}
	}
}

func mockSend(ctx context.Context, conn *websocket.Conn, msg signal.Message) error {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	return wsjson.Write(ctx, conn, msg)
}
