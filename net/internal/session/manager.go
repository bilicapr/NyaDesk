package session

import (
	"context"
	"crypto/subtle"
	"errors"
	"log/slog"
	"net"
	"net/netip"
	"sync"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

const (
	approvalTimeout = 45 * time.Second
	gatherTimeout   = 4 * time.Second
	probeTimeout    = 4 * time.Second
	maxSessions     = 8
)

const (
	CandidatesEmpty  = "CANDIDATES_EMPTY"
	ProbeTimeout     = "PROBE_TIMEOUT"
	HandshakeFailed  = "QUIC_HANDSHAKE_FAILED"
	IdentityMismatch = "PEER_IDENTITY_MISMATCH"
	RelayUnavailable = "RELAY_UNAVAILABLE"
)

type Signaler interface {
	Send(context.Context, string, signal.Payload) error
}

type Sink interface {
	Event(role, name string, data any)
	Broadcast(role string, kind byte, data []byte)
}

type Manager struct {
	ctx       context.Context
	sockets   punch.Sockets
	transport *quicx.Transport
	id        *device.Identity
	sink      Sink
	log       *slog.Logger
	password  string
	mu        sync.Mutex
	sessions  map[string]*entry
	stopped   bool
	workers   sync.WaitGroup
}

type entry struct {
	id                                     string
	number                                 uint64
	peer, role                             string
	devicePin, certPin, password           string
	pairingCode, fromName, fromPlatform    string
	viewOnly                               bool
	initial                                []signal.Candidate
	stun                                   []string
	signaler                               Signaler
	ctx                                    context.Context
	cancel                                 context.CancelFunc
	answers                                chan signal.Payload
	updates                                chan signal.Candidate
	state                                  State
	addr                                   string
	approval                               bool
	approved                               bool
	uiNotified                             bool
	link                                   *quicx.Session
	video                                  chan []byte
	input                                  chan []byte
	pressed                                map[button]struct{}
}

type stateEvent struct {
	SessionID string     `json:"session_id"`
	State     State      `json:"state"`
	Transport string     `json:"transport"`
	Addr      string     `json:"addr,omitempty"`
	Error     *ipc.Fault `json:"error,omitempty"`
}

func New(ctx context.Context, sockets punch.Sockets, transport *quicx.Transport, id *device.Identity, sink Sink, log *slog.Logger, password string) *Manager {
	return &Manager{ctx: ctx, sockets: sockets, transport: transport, id: id, sink: sink, log: log, password: password, sessions: make(map[string]*entry)}
}

func (m *Manager) add(e *entry) error {
	if m.stopped || m.ctx.Err() != nil {
		return errors.New("session manager is shutting down")
	}
	if len(m.sessions) >= maxSessions {
		return errors.New("too many sessions")
	}
	if _, ok := m.sessions[e.id]; ok {
		return errors.New("session ID already in use")
	}
	e.ctx, e.cancel = context.WithCancel(m.ctx)
	e.answers = make(chan signal.Payload, 1)
	e.updates = make(chan signal.Candidate, punch.MaxCandidates)
	e.video = make(chan []byte, 4)
	e.input = make(chan []byte, 32)
	e.pressed = make(map[button]struct{})
	m.sessions[e.id] = e
	m.move(e, Connecting, nil)
	return nil
}

// move is called with m.mu held. Once terminal, an entry cannot emit more events.
func (m *Manager) move(e *entry, to State, failure *ipc.Fault) bool {
	if !transition(e.state, to) {
		return false
	}
	e.state = to
	attrs := []any{"session_id", e.id, "role", e.role, "state", to}
	if e.addr != "" {
		attrs = append(attrs, "addr", e.addr)
	}
	if failure != nil {
		attrs = append(attrs, "code", failure.Code, "error", failure.Message)
	}
	m.log.Info("session state", attrs...)
	m.sink.Event(e.role, "session.state", stateEvent{e.id, to, "quic", e.addr, failure})
	if e.role == ipc.Host && e.uiNotified && !e.approved && (to == Failed || to == Closed) {
		m.sink.Event(ipc.UI, "session.state", stateEvent{e.id, to, "quic", e.addr, failure})
	}
	return true
}

func (m *Manager) finish(e *entry, failure *ipc.Fault) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.finishLocked(e, failure)
}

func (m *Manager) finishLocked(e *entry, failure *ipc.Fault) {
	if current := m.sessions[e.id]; current != e {
		return
	}
	m.release(e)
	if failure == nil {
		m.move(e, Closed, nil)
	} else {
		m.move(e, Failed, failure)
		if failure.Code == ProbeTimeout {
			m.sink.Event(e.role, "error", fault(RelayUnavailable, errors.New("no relay transport is configured")))
		}
	}
	delete(m.sessions, e.id)
	e.cancel()
	if e.link != nil {
		if failure == nil {
			e.link.Close()
		} else {
			e.link.CloseFailure(failure.Code)
		}
	}
}

func (m *Manager) Start(s Signaler, peer, pin, password, mode, pairingCode, fromName, fromPlatform string, stun []string) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	number, id := newID()
	e := &entry{
		id:           id,
		number:       number,
		role:         ipc.UI,
		peer:         peer,
		devicePin:    pin,
		password:     password,
		pairingCode:  pairingCode,
		fromName:     fromName,
		fromPlatform: fromPlatform,
		viewOnly:     mode == "view",
		signaler:     s,
		stun:         stun,
	}
	if err := m.add(e); err != nil {
		return "", err
	}
	m.workers.Go(func() { m.offer(e) })
	return id, nil
}

// Policy is the local acceptance policy forwarded to the host with each offer.
type Policy struct {
	AutoAccept        bool
	AllowControl      bool
	FPS               int
	BitrateKbps       int
	Resolution        string
	Codec             string
	ActivePairingCode string
	UIOnline          bool
}

func (m *Manager) Signal(s Signaler, from string, p signal.Payload, knownPin string, stun []string, policy Policy) {
	number, ok := parseID(p.SessionID)
	if !ok || !device.ValidID(from) || from == m.id.ID {
		return
	}
	if reason := m.handleSignal(s, from, number, p, knownPin, stun, policy); reason != "" {
		_ = s.Send(m.ctx, from, signal.Payload{Kind: "reject", SessionID: p.SessionID, Reason: reason})
	}
}

func (m *Manager) handleSignal(s Signaler, from string, number uint64, p signal.Payload, knownPin string, stun []string, policy Policy) string {
	m.mu.Lock()
	defer m.mu.Unlock()
	e := m.sessions[p.SessionID]
	if e != nil && (e.peer != from || e.signaler != s) {
		return ""
	}
	switch p.Kind {
	case "offer":
		if e != nil {
			return ""
		}
		if !device.ValidFingerprint(p.CertFingerprint) {
			m.sink.Event(ipc.Host, "error", fault(IdentityMismatch, quicx.ErrPeerIdentity))
			return ""
		}
		var autoAccept, requiresApproval, hasPairingCode bool
		if p.PairingCode != "" {
			if policy.ActivePairingCode == "" || subtle.ConstantTimeCompare([]byte(p.PairingCode), []byte(policy.ActivePairingCode)) != 1 {
				return "配对码无效或已过期"
			}
			hasPairingCode = true
			autoAccept = policy.AutoAccept
			requiresApproval = !policy.AutoAccept
		} else {
			if !policy.UIOnline {
				return "需要被控端确认，但对方未开启桌面端界面"
			}
			hasPairingCode = false
			autoAccept = false
			requiresApproval = true
		}
		e = &entry{
			id:         p.SessionID,
			number:     number,
			role:       ipc.Host,
			peer:       from,
			devicePin:  knownPin,
			certPin:    p.CertFingerprint,
			initial:    p.Candidates,
			signaler:   s,
			stun:       stun,
			uiNotified: requiresApproval,
		}
		if err := m.add(e); err != nil {
			return ""
		}
		m.sink.Event(ipc.Host, "session.incoming", map[string]any{
			"session_id":        e.id,
			"from_device_id":    from,
			"from_name":         p.FromName,
			"from_platform":     p.FromPlatform,
			"from_public_ip":    p.FromPublicIP,
			"fingerprint":       p.CertFingerprint,
			"auto_accept":       autoAccept,
			"requires_approval": requiresApproval,
			"has_pairing_code":  hasPairingCode,
			"allow_control":     policy.AllowControl,
			"fps":               policy.FPS,
			"bitrate_kbps":      policy.BitrateKbps,
			"resolution":        policy.Resolution,
			"codec":             policy.Codec,
		})
		if requiresApproval {
			m.sink.Event(ipc.UI, "session.incoming", map[string]any{
				"session_id":        e.id,
				"from_device_id":    from,
				"from_name":         p.FromName,
				"from_platform":     p.FromPlatform,
				"from_public_ip":    p.FromPublicIP,
				"fingerprint":       p.CertFingerprint,
				"requires_approval": true,
				"has_pairing_code":  hasPairingCode,
				"allow_control":     policy.AllowControl,
			})
		}
		m.workers.Go(func() { m.awaitApproval(e) })
	case "answer":
		if e == nil || e.role != ipc.UI || e.state != Connecting {
			return ""
		}
		select {
		case e.answers <- p:
		default:
		}
	case "candidate":
		if e == nil || e.state != Connecting || p.Candidate == nil {
			return ""
		}
		select {
		case e.updates <- *p.Candidate:
		default:
		}
	case "reject":
		if e != nil && e.state == Connecting {
			m.finishLocked(e, fault("SIGNAL_REJECTED", errors.New(p.Reason)))
		}
	}
	return ""
}

// Offline can arrive at any time, including after direct QUIC has started.
func (m *Manager) Offline(peer string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, e := range m.sessions {
		if e.peer == peer && e.role == ipc.UI && e.state == Connecting {
			m.finishLocked(e, fault("DEVICE_OFFLINE", errors.New("peer is offline")))
		}
	}
}

func (m *Manager) Accept(id string, allow quicx.Permission) error {
	if !allow.View {
		return errors.New("view permission is required to accept a session")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	e := m.sessions[id]
	if e == nil || e.role != ipc.Host || e.approval || e.state != Connecting {
		return errors.New("no incoming session awaiting approval")
	}
	e.approval = true
	e.approved = true
	m.workers.Go(func() { m.answer(e, allow) })
	return nil
}

func (m *Manager) Reject(id, reason string) error {
	m.mu.Lock()
	e := m.sessions[id]
	if e == nil || e.role != ipc.Host || e.approval || e.state != Connecting {
		m.mu.Unlock()
		return errors.New("no incoming session awaiting approval")
	}
	e.approval = true
	m.finishLocked(e, fault("SIGNAL_REJECTED", errors.New(reason)))
	m.mu.Unlock()
	return e.signaler.Send(m.ctx, e.peer, signal.Payload{Kind: "reject", SessionID: e.id, Reason: reason})
}

func (m *Manager) awaitApproval(e *entry) {
	timer := time.NewTimer(approvalTimeout)
	defer timer.Stop()
	select {
	case <-e.ctx.Done():
	case <-timer.C:
		_ = m.Reject(e.id, "local approval timed out")
	}
}

func (m *Manager) CloseSession(role, id string) error {
	m.mu.Lock()
	e := m.sessions[id]
	if e == nil || e.role != role {
		m.mu.Unlock()
		return errors.New("session not found")
	}
	connecting := e.state == Connecting
	m.finishLocked(e, nil)
	m.mu.Unlock()
	if connecting {
		reason := "session closed"
		if role == ipc.UI {
			reason = "controller cancelled"
		}
		_ = e.signaler.Send(m.ctx, e.peer, signal.Payload{Kind: "reject", SessionID: id, Reason: reason})
	}
	return nil
}

func (m *Manager) Disconnected(role string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, e := range m.sessions {
		if e.role == role {
			m.finishLocked(e, nil)
		}
	}
}

func (m *Manager) Close() {
	m.mu.Lock()
	m.stopped = true
	for _, e := range m.sessions {
		m.finishLocked(e, nil)
	}
	m.mu.Unlock()
	m.workers.Wait()
}

func (m *Manager) gather(e *entry) []signal.Candidate {
	ctx, cancel := context.WithTimeout(e.ctx, gatherTimeout)
	defer cancel()
	return m.sockets.Gather(ctx, e.stun)
}

func (m *Manager) probe(e *entry, candidates []signal.Candidate) ([]netip.AddrPort, error) {
	ctx, cancel := context.WithTimeout(e.ctx, probeTimeout)
	defer cancel()
	endpoints, err := m.sockets.Probe(ctx, e.number, candidates, e.updates)
	if err == nil {
		m.log.Info("udp probes received", "session_id", e.id, "role", e.role, "candidates", len(endpoints))
	}
	return endpoints, err
}

func (m *Manager) offer(e *entry) {
	local := m.gather(e)
	if len(local) == 0 {
		m.finish(e, fault(CandidatesEmpty, punch.ErrEmpty))
		return
	}
	noPasswordRequired := false
	if err := e.signaler.Send(e.ctx, e.peer, signal.Payload{
		Kind:             "offer",
		SessionID:        e.id,
		CertFingerprint:  device.CertFingerprint(m.id.Public),
		Candidates:       local,
		PasswordRequired: &noPasswordRequired,
		PairingCode:      e.pairingCode,
		FromName:         e.fromName,
		FromPlatform:     e.fromPlatform,
		FromPublicIP:     pickPublicIP(local),
	}); err != nil {
		m.finish(e, fault(signal.ErrorCode(err), err))
		return
	}
	timer := time.NewTimer(approvalTimeout + gatherTimeout + 5*time.Second)
	defer timer.Stop()
	var reply signal.Payload
	select {
	case <-e.ctx.Done():
		return
	case <-timer.C:
		m.finish(e, fault("SIGNAL_REJECTED", errors.New("signaling answer timed out")))
		return
	case reply = <-e.answers:
	}
	if !device.ValidFingerprint(reply.CertFingerprint) {
		m.finish(e, fault(IdentityMismatch, quicx.ErrPeerIdentity))
		return
	}
	endpoints, err := m.probe(e, reply.Candidates)
	if err != nil {
		m.finish(e, networkFault(err))
		return
	}
	c, err := m.dial(e, endpoints, reply.CertFingerprint)
	if err != nil {
		m.finish(e, networkFault(err))
		return
	}
	defer c.CloseWithError(0, "session ended")
	if !m.authorizing(e, c.RemoteAddr()) {
		return
	}
	ctx, cancel := context.WithTimeout(e.ctx, 6*time.Second)
	link, err := quicx.AuthorizeClient(ctx, c, e.id, e.password, e.viewOnly)
	cancel()
	if err != nil {
		m.finish(e, fault("AUTH_FAILED", err))
		return
	}
	m.connected(e, link)
}

// Dial checked paths in order, with bounded time per path and overall.
func (m *Manager) dial(e *entry, endpoints []netip.AddrPort, pin string) (*quic.Conn, error) {
	ctx, cancel := context.WithTimeout(e.ctx, 8*time.Second)
	defer cancel()
	var last error
	for _, addr := range endpoints {
		attempt, stop := context.WithTimeout(ctx, 2*time.Second)
		c, err := m.transport.Dial(attempt, addr, e.id, quicx.PeerIdentity{ID: e.peer, DeviceFingerprint: e.devicePin, CertFingerprint: pin})
		stop()
		if err == nil {
			return c, nil
		}
		if isIdentityMismatch(err) {
			return nil, quicx.ErrPeerIdentity
		}
		last = err
		if ctx.Err() != nil {
			break
		}
	}
	return nil, last
}

func (m *Manager) answer(e *entry, allow quicx.Permission) {
	local := m.gather(e)
	if len(local) == 0 {
		m.finish(e, fault(CandidatesEmpty, punch.ErrEmpty))
		return
	}
	pending, stop := m.transport.Expect(e.id, quicx.PeerIdentity{ID: e.peer, DeviceFingerprint: e.devicePin, CertFingerprint: e.certPin})
	defer stop()
	if err := e.signaler.Send(e.ctx, e.peer, signal.Payload{
		Kind: "answer", SessionID: e.id, CertFingerprint: device.CertFingerprint(m.id.Public), Candidates: local,
	}); err != nil {
		m.finish(e, fault(signal.ErrorCode(err), err))
		return
	}
	if _, err := m.probe(e, e.initial); err != nil {
		m.finish(e, networkFault(err))
		return
	}
	ctx, cancel := context.WithTimeout(e.ctx, 9*time.Second)
	defer cancel()
	h, err := pending.Accept(ctx)
	if err != nil {
		m.finish(e, networkFault(err))
		return
	}
	defer h.Close()
	if !m.authorizing(e, h.RemoteAddr()) {
		return
	}
	authCtx, stopAuth := context.WithTimeout(e.ctx, 6*time.Second)
	link, err := quicx.AuthorizeHost(authCtx, h, allow, m.password)
	stopAuth()
	if err != nil {
		m.finish(e, fault("AUTH_FAILED", err))
		return
	}
	m.connected(e, link)
}

func (m *Manager) authorizing(e *entry, addr net.Addr) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	e.addr = addr.String()
	return m.move(e, Authorizing, nil)
}

func pickPublicIP(candidates []signal.Candidate) string {
	for _, c := range candidates {
		if c.Type == "srflx" {
			if host, _, err := net.SplitHostPort(c.Addr); err == nil && host != "" {
				return host
			}
		}
	}
	for _, c := range candidates {
		host, _, err := net.SplitHostPort(c.Addr)
		if err != nil || host == "" {
			continue
		}
		if addr, err := netip.ParseAddr(host); err == nil && !addr.IsLoopback() {
			return host
		}
	}
	return ""
}

func fault(code string, err error) *ipc.Fault { return &ipc.Fault{Code: code, Message: err.Error()} }

func isIdentityMismatch(err error) bool {
	if errors.Is(err, quicx.ErrPeerIdentity) {
		return true
	}
	var qerr *quic.TransportError
	// QUIC maps VerifyPeerCertificate failure to the TLS bad_certificate alert.
	return errors.As(err, &qerr) && qerr.ErrorCode == 0x12a
}

func networkFault(err error) *ipc.Fault {
	switch {
	case errors.Is(err, punch.ErrEmpty):
		return fault(CandidatesEmpty, err)
	case errors.Is(err, punch.ErrTimeout):
		return fault(ProbeTimeout, err)
	case isIdentityMismatch(err):
		return fault(IdentityMismatch, err)
	default:
		return fault(HandshakeFailed, err)
	}
}
