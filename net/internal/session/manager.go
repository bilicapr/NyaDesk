package session

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/relay"
	"nyadesk/net/internal/signal"
)

const (
	approvalTimeout = 45 * time.Second
	gatherTimeout   = 3 * time.Second
	probeTimeout    = 4 * time.Second
	maxSessions     = 8
	inputQueueCap   = 256
)

const (
	CandidatesEmpty  = "CANDIDATES_EMPTY"
	ProbeTimeout     = "PROBE_TIMEOUT"
	HandshakeFailed  = "QUIC_HANDSHAKE_FAILED"
	IdentityMismatch = "PEER_IDENTITY_MISMATCH"
	RelayUnavailable = "RELAY_UNAVAILABLE"
	WriteTimeout     = "QUIC_WRITE_TIMEOUT"
	NetworkLost      = "NETWORK_LOST"
)

type Signaler interface {
	Send(context.Context, string, signal.Payload) error
}

// RelayDialer is an optional interface implemented by Signaler (e.g. *signal.Client)
// to open an end-to-end encrypted QUIC-over-WebSocket relay tunnel on symmetric NAT.
type RelayDialer interface {
	DialRelay(ctx context.Context, relayBaseURL, sessionID, role, peerID string) (*relay.PacketConn, net.Addr, error)
}

type Sink interface {
	Event(role, name string, data any)
	Broadcast(role string, kind byte, data []byte)
}

// CoalescedSink is an optional interface implemented by Sink (e.g. *ipc.Server)
// to deliver latest-wins coalesced input events (mouse_move) without filling queues.
type CoalescedSink interface {
	BroadcastCoalesced(role string, kind byte, data []byte)
}

type queuedInput struct {
	ev  quicx.InputEvent
	raw json.RawMessage
}

type Manager struct {
	ctx      context.Context
	network  *networkPath
	id       *device.Identity
	sink     Sink
	log      *slog.Logger
	password string
	mu       sync.Mutex
	sessions map[string]*entry
	stopped  bool
	workers  sync.WaitGroup
	retired  sync.WaitGroup
}

// networkPath is immutable except for refs, guarded by Manager.mu. Running
// sessions hold onto the UDP sockets on which they negotiated their connection.
type networkPath struct {
	sockets   punch.Sockets
	transport *quicx.Transport
	owned     bool
	refs      int
}

type entry struct {
	network                             *networkPath
	id                                  string
	number                              uint64
	requestID                           string
	peer, role                          string
	devicePin, certPin, password        string
	pairingCode, fromName, fromPlatform string
	viewOnly                            bool
	relayEnabled                        bool
	relayURL                            string
	initial                             []signal.Candidate
	stun                                []string
	signaler                            Signaler
	ctx                                 context.Context
	cancel                              context.CancelFunc
	answers                             chan signal.Payload
	updates                             chan signal.Candidate
	relayReq                            chan struct{}
	state                               State
	transport                           string
	addr                                string
	approval                            bool
	approved                            bool
	uiNotified                          bool
	link                                *quicx.Session
	video                               chan []byte
	input                               chan queuedInput
	mouseMu                             sync.Mutex
	latestMouse                         *queuedInput
	mouseNotify                         chan struct{}
	pressed                             map[button]struct{}

	// Congestion, ABR feedback, and IDR recovery state
	lastRTTUs    atomic.Int64
	hostDropped  atomic.Uint64
	hostAwaitIDR atomic.Bool
	uiAwaitIDR   atomic.Bool
	idrMu        sync.Mutex
	lastIDRSent  time.Time
	lastFBNotify time.Time
}

type stateEvent struct {
	SessionID   string     `json:"session_id"`
	RequestID   string     `json:"request_id,omitempty"`
	Role        string     `json:"role,omitempty"`
	State       State      `json:"state"`
	Transport   string     `json:"transport"`
	Addr        string     `json:"addr,omitempty"`
	Error       *ipc.Fault `json:"error,omitempty"`
	Recoverable bool       `json:"recoverable,omitempty"`
}

func New(ctx context.Context, sockets punch.Sockets, transport *quicx.Transport, id *device.Identity, sink Sink, log *slog.Logger, password string) *Manager {
	return &Manager{ctx: ctx, network: &networkPath{sockets: sockets, transport: transport, refs: 1}, id: id, sink: sink, log: log, password: password, sessions: make(map[string]*entry)}
}

// NewOwned is New with the manager taking responsibility for shutting down the
// initial sockets and transport, just as it does for replacements.
func NewOwned(ctx context.Context, sockets punch.Sockets, transport *quicx.Transport, id *device.Identity, sink Sink, log *slog.Logger, password string) *Manager {
	m := New(ctx, sockets, transport, id, sink, log, password)
	m.network.owned = true
	return m
}

// ReplaceNetwork transfers ownership of the new path to the manager if it is
// still running. Existing/pending sessions continue on their original path.
func (m *Manager) ReplaceNetwork(sockets punch.Sockets, transport *quicx.Transport) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.stopped || m.ctx.Err() != nil {
		return false
	}
	m.releaseNetwork(m.network)
	m.network = &networkPath{sockets: sockets, transport: transport, owned: true, refs: 1}
	return true
}

func (m *Manager) RefreshSTUN(stun []string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.stopped {
		m.network.sockets.InvalidateSTUNCache()
		m.network.sockets.WarmSTUN(m.ctx, stun)
	}
}

// releaseNetwork runs under m.mu but shutdown runs outside it: transport
// cleanup can wait on QUIC listeners and must not block session dispatch.
func (m *Manager) releaseNetwork(path *networkPath) {
	if path == nil {
		return
	}
	path.refs--
	if path.refs == 0 && path.owned {
		m.retired.Go(func() {
			if path.transport != nil {
				path.transport.Close()
			}
			path.sockets.Close()
		})
	}
}

func (m *Manager) runNegotiation(e *entry, work func()) {
	e.network.refs++
	m.workers.Go(func() {
		defer func() {
			m.mu.Lock()
			m.releaseNetwork(e.network)
			m.mu.Unlock()
		}()
		work()
	})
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
	if e.transport == "" {
		e.transport = "quic"
	}
	e.ctx, e.cancel = context.WithCancel(m.ctx)
	e.answers = make(chan signal.Payload, 1)
	e.updates = make(chan signal.Candidate, punch.MaxCandidates)
	e.relayReq = make(chan struct{}, 1)
	e.video = make(chan []byte, 4)
	e.input = make(chan queuedInput, inputQueueCap)
	e.mouseNotify = make(chan struct{}, 1)
	e.pressed = make(map[button]struct{})
	e.network = m.network
	e.network.refs++
	m.sessions[e.id] = e
	m.move(e, Connecting, nil, "session created")
	return nil
}

// move is called with m.mu held. Once terminal, an entry cannot emit more events.
func (m *Manager) move(e *entry, to State, failure *ipc.Fault, reasons ...string) bool {
	if !transition(e.state, to) {
		return false
	}
	from := e.state
	e.state = to
	reason := "state transition"
	if len(reasons) > 0 && reasons[0] != "" {
		reason = reasons[0]
	}
	attrs := []any{"session_id", e.id, "role", e.role, "state", to, "transport", e.transport,
		"reason", reason, "from_state", from}
	if e.addr != "" {
		attrs = append(attrs, "addr", e.addr)
	}
	if failure != nil {
		attrs = append(attrs, "code", failure.Code, "error", failure.Message)
	}
	m.log.Info("session state", attrs...)
	recoverable := failure != nil && (failure.Code == NetworkLost || failure.Code == WriteTimeout || failure.Code == ProbeTimeout)
	ev := stateEvent{SessionID: e.id, RequestID: e.requestID, Role: e.role, State: to, Transport: e.transport, Addr: e.addr, Error: failure, Recoverable: recoverable}
	m.sink.Event(e.role, "session.state", ev)
	// A controlled machine must see every session that actually comes up,
	// whether the user approved it by hand or auto_accept waved it through.
	// uiNotified only tracks whether an approval popup was ever raised, so
	// keying off it left auto-accepted sessions completely invisible on the
	// host UI. Connecting and Authorizing stay internal to the host process.
	if e.role == ipc.Host && (to == Connected || to == Closed || to == Failed) {
		m.sink.Event(ipc.UI, "session.state", ev)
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
		m.move(e, Closed, nil, "session finished cleanly")
	} else {
		m.move(e, Failed, failure, "failure: "+failure.Code)
		if failure.Code == ProbeTimeout {
			m.sink.Event(e.role, "error", fault(RelayUnavailable, errors.New("no relay transport is available")))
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
	m.releaseNetwork(e.network)
}

// StartOption configures optional parameters such as relay fallback for Start.
type StartOption struct {
	RequestID    string
	RelayEnabled bool
	RelayURL     string
}

func (m *Manager) Start(s Signaler, peer, pin, password, mode, pairingCode, fromName, fromPlatform string, stun []string, opts ...StartOption) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	number, id := newID()
	relayEnabled := true
	relayURL := ""
	requestID := ""
	if len(opts) > 0 {
		requestID = opts[0].RequestID
		relayEnabled = opts[0].RelayEnabled
		relayURL = opts[0].RelayURL
	}
	e := &entry{
		id:           id,
		number:       number,
		requestID:    requestID,
		role:         ipc.UI,
		peer:         peer,
		devicePin:    pin,
		password:     password,
		pairingCode:  pairingCode,
		fromName:     fromName,
		fromPlatform: fromPlatform,
		viewOnly:     mode == "view",
		relayEnabled: relayEnabled,
		relayURL:     relayURL,
		signaler:     s,
		stun:         stun,
	}
	if err := m.add(e); err != nil {
		return "", err
	}
	m.runNegotiation(e, func() { m.offer(e) })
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
	RelayEnabled      bool
	RelayURL          string
}

func (m *Manager) Signal(s Signaler, from string, p signal.Payload, knownPin string, stun []string, policy Policy) {
	number, ok := parseID(p.SessionID)
	if !ok || !device.ValidID(from) || from == m.id.ID {
		m.log.Debug("signal ignored", "kind", p.Kind, "session_id", p.SessionID, "from", from,
			"reason", "invalid session id, peer id, or self-addressed signal")
		return
	}
	count := len(p.Candidates)
	if p.Candidate != nil {
		count++
	}
	summary := candidateSummary(p.Candidates)
	if p.Candidate != nil {
		summary = p.Candidate.Type + "/" + p.Candidate.Family + "=" + p.Candidate.Addr
	}
	attrs := []any{"kind", p.Kind, "session_id", p.SessionID, "peer", from, "candidates", count,
		"summary", summary, "pairing_code", p.PairingCode != ""}
	if p.Kind == "reject" {
		attrs = append(attrs, "reason_text", p.Reason)
	}
	if p.Kind == "offer" {
		m.log.Info("signal received", attrs...)
	} else {
		m.log.Debug("signal received", attrs...)
	}
	if reason := m.handleSignal(s, from, number, p, knownPin, stun, policy); reason != "" {
		m.log.Warn("signal rejected", "kind", p.Kind, "session_id", p.SessionID, "peer", from,
			"reason", reason)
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
			m.log.Debug("duplicate offer ignored", "session_id", p.SessionID, "peer", from)
			return ""
		}
		if !device.ValidFingerprint(p.CertFingerprint) {
			m.log.Warn("offer rejected", "session_id", p.SessionID, "peer", from,
				"reason", "invalid certificate fingerprint")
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
		m.log.Info("offer accepted for negotiation", "session_id", p.SessionID, "peer", from,
			"from_name", p.FromName, "from_platform", p.FromPlatform,
			"from_public_ip", p.FromPublicIP, "auto_accept", autoAccept,
			"requires_approval", requiresApproval, "has_pairing_code", hasPairingCode,
			"relay_enabled", policy.RelayEnabled, "allow_control", policy.AllowControl)
		e = &entry{
			id:           p.SessionID,
			number:       number,
			role:         ipc.Host,
			peer:         from,
			devicePin:    knownPin,
			certPin:      p.CertFingerprint,
			initial:      p.Candidates,
			signaler:     s,
			stun:         stun,
			uiNotified:   requiresApproval,
			relayEnabled: policy.RelayEnabled,
			relayURL:     policy.RelayURL,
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
			m.log.Debug("answer ignored", "session_id", p.SessionID, "peer", from,
				"reason", "no matching connecting ui session")
			return ""
		}
		m.log.Info("answer received", "session_id", e.id, "role", e.role,
			"candidates", len(p.Candidates), "summary", candidateSummary(p.Candidates))
		select {
		case e.answers <- p:
		default:
			m.log.Warn("answer dropped", "session_id", e.id, "reason", "answer channel full")
		}
	case "candidate":
		if e == nil || e.state != Connecting || p.Candidate == nil {
			m.log.Debug("trickle candidate ignored", "session_id", p.SessionID, "peer", from,
				"reason", "no connecting session for candidate")
			return ""
		}
		m.log.Debug("trickle candidate received", "session_id", e.id, "role", e.role,
			"addr", p.Candidate.Addr, "family", p.Candidate.Family, "type", p.Candidate.Type)
		select {
		case e.updates <- *p.Candidate:
		default:
			m.log.Warn("trickle candidate dropped", "session_id", e.id, "addr", p.Candidate.Addr,
				"reason", "candidate queue full")
		}
	case "relay":
		if e == nil || e.state != Connecting {
			m.log.Debug("relay request ignored", "session_id", p.SessionID, "peer", from,
				"reason", "no connecting session")
			return ""
		}
		m.log.Info("relay requested by peer", "session_id", e.id, "role", e.role,
			"relay_url", e.relayURL, "relay_enabled", e.relayEnabled)
		select {
		case e.relayReq <- struct{}{}:
		default:
			m.log.Debug("relay request coalesced", "session_id", e.id)
		}
	case "reject":
		if e != nil && e.state == Connecting {
			m.log.Info("peer rejected session", "session_id", e.id, "role", e.role,
				"reason", p.Reason)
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
	m.runNegotiation(e, func() { m.answer(e, allow) })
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
	if !m.stopped {
		m.stopped = true
		for _, e := range m.sessions {
			m.finishLocked(e, nil)
		}
		m.releaseNetwork(m.network)
	}
	m.mu.Unlock()
	m.workers.Wait()
	m.retired.Wait()
}

// stunWaitForCandidates bounds how long the first offer/answer waits for a
// srflx mapping before it goes out with host candidates only.
const stunWaitForCandidates = 1200 * time.Millisecond

func hasSrflx(candidates []signal.Candidate) bool {
	for _, c := range candidates {
		if c.Type == "srflx" {
			return true
		}
	}
	return false
}

func (m *Manager) gatherImmediateAndTrickle(e *entry) []signal.Candidate {
	start := time.Now()
	trickle := func(c signal.Candidate) {
		cand := c
		m.log.Debug("trickling local candidate", "session_id", e.id, "role", e.role,
			"addr", c.Addr, "family", c.Family, "type", c.Type)
		_ = e.signaler.Send(e.ctx, e.peer, signal.Payload{
			Kind:      "candidate",
			SessionID: e.id,
			Candidate: &cand,
		})
	}
	local := e.network.sockets.GatherStream(e.ctx, e.stun, trickle)
	m.log.Info("gather stream returned", "session_id", e.id, "role", e.role,
		"count", len(local), "has_srflx", hasSrflx(local), "summary", candidateSummary(local),
		"elapsed_ms", time.Since(start).Milliseconds())
	if len(local) == 0 {
		m.log.Warn("immediate gather empty; retrying blocking gather", "session_id", e.id, "role", e.role,
			"timeout_ms", gatherTimeout.Milliseconds())
		ctx, cancel := context.WithTimeout(e.ctx, gatherTimeout)
		defer cancel()
		local = e.network.sockets.Gather(ctx, e.stun)
		m.log.Info("blocking gather returned", "session_id", e.id, "role", e.role,
			"count", len(local), "summary", candidateSummary(local),
			"elapsed_ms", time.Since(start).Milliseconds())
	} else if len(e.stun) > 0 && !hasSrflx(local) {
		// GatherStream returns host candidates immediately and refreshes STUN in
		// the background. The first session after start-up has no cached mapping
		// yet, so its offer/answer would carry only private addresses the peer
		// can never reach, and it falls back to relay. Wait briefly for srflx.
		m.log.Info("waiting for srflx mapping before signaling", "session_id", e.id, "role", e.role,
			"wait_ms", stunWaitForCandidates.Milliseconds())
		ctx, cancel := context.WithTimeout(e.ctx, stunWaitForCandidates)
		defer cancel()
		if refreshed := e.network.sockets.Gather(ctx, e.stun); len(refreshed) > 0 {
			local = refreshed
			m.log.Info("srflx wait returned candidates", "session_id", e.id, "role", e.role,
				"count", len(local), "has_srflx", hasSrflx(local), "summary", candidateSummary(local),
				"elapsed_ms", time.Since(start).Milliseconds())
		} else {
			m.log.Warn("srflx wait returned no candidates; keeping host candidates",
				"session_id", e.id, "role", e.role,
				"elapsed_ms", time.Since(start).Milliseconds())
		}
	}
	return local
}

// candidateSummary renders address families and candidate types so a relay
// fallback can be explained from the log alone: v6-only peers against a v4-only
// host, or a missing srflx mapping, look completely different here.
func candidateSummary(candidates []signal.Candidate) string {
	v4, v6, srflx, host := 0, 0, 0, 0
	sample := make([]string, 0, 8)
	for _, c := range candidates {
		switch c.Family {
		case "ipv4":
			v4++
		case "ipv6":
			v6++
		}
		if c.Type == "srflx" {
			srflx++
		} else {
			host++
		}
		if len(sample) < 8 {
			sample = append(sample, c.Type+"/"+c.Family+"="+c.Addr)
		}
	}
	return fmt.Sprintf("v4=%d v6=%d srflx=%d host=%d [%s]",
		v4, v6, srflx, host, strings.Join(sample, " "))
}

func addrList(addrs []netip.AddrPort) string {
	out := make([]string, 0, len(addrs))
	for i, a := range addrs {
		if i >= 8 {
			break
		}
		out = append(out, a.String())
	}
	return strings.Join(out, " ")
}

func (m *Manager) probe(ctx context.Context, e *entry, candidates []signal.Candidate) ([]netip.AddrPort, error) {
	start := time.Now()
	pctx, cancel := context.WithTimeout(ctx, probeTimeout)
	defer cancel()
	m.log.Info("peer candidates", "session_id", e.id, "role", e.role,
		"count", len(candidates), "summary", candidateSummary(candidates),
		"timeout_ms", probeTimeout.Milliseconds())
	m.log.Info("probe starting", "session_id", e.id, "role", e.role,
		"started_at", start.Format(time.RFC3339Nano))
	endpoints, err := e.network.sockets.Probe(pctx, e.number, candidates, e.updates)
	duration := time.Since(start)
	if err == nil {
		m.log.Info("udp probes received", "session_id", e.id, "role", e.role,
			"candidates", len(endpoints), "endpoints", addrList(endpoints),
			"duration_ms", duration.Milliseconds())
	} else {
		m.log.Info("udp probes failed", "session_id", e.id, "role", e.role, "error", err,
			"duration_ms", duration.Milliseconds(), "candidates", len(candidates))
	}
	return endpoints, err
}

func (m *Manager) offer(e *entry) {
	start := time.Now()
	m.log.Info("offer flow started", "session_id", e.id, "role", e.role, "peer", e.peer,
		"relay_enabled", e.relayEnabled, "relay_url", e.relayURL, "stun_servers", len(e.stun))
	local := m.gatherImmediateAndTrickle(e)
	m.log.Info("local candidates", "session_id", e.id, "role", e.role,
		"count", len(local), "summary", candidateSummary(local),
		"gather_ms", time.Since(start).Milliseconds())
	if len(local) == 0 {
		m.finish(e, fault(CandidatesEmpty, punch.ErrEmpty))
		return
	}
	noPasswordRequired := false
	sendStart := time.Now()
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
		m.log.Warn("offer send failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(sendStart).Milliseconds(), "error", err)
		m.finish(e, fault(signal.ErrorCode(err), err))
		return
	}
	m.log.Info("offer sent", "session_id", e.id, "role", e.role, "peer", e.peer,
		"candidates", len(local), "public_ip", pickPublicIP(local),
		"elapsed_ms", time.Since(sendStart).Milliseconds())
	timer := time.NewTimer(approvalTimeout + gatherTimeout + 5*time.Second)
	defer timer.Stop()
	var reply signal.Payload
	waitStart := time.Now()
	select {
	case <-e.ctx.Done():
		m.log.Debug("offer flow canceled while waiting for answer", "session_id", e.id,
			"elapsed_ms", time.Since(waitStart).Milliseconds())
		return
	case <-timer.C:
		m.log.Warn("answer wait timed out", "session_id", e.id,
			"elapsed_ms", time.Since(waitStart).Milliseconds())
		m.finish(e, fault("SIGNAL_REJECTED", errors.New("signaling answer timed out")))
		return
	case reply = <-e.answers:
		m.log.Info("answer waited", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(waitStart).Milliseconds(),
			"candidates", len(reply.Candidates), "summary", candidateSummary(reply.Candidates))
	}
	if !device.ValidFingerprint(reply.CertFingerprint) {
		m.log.Warn("answer fingerprint invalid", "session_id", e.id, "role", e.role)
		m.finish(e, fault(IdentityMismatch, quicx.ErrPeerIdentity))
		return
	}

	var (
		c            *quic.Conn
		relayCleanup func()
		err          error
	)
	endpoints, probeErr := m.probe(e.ctx, e, reply.Candidates)
	if probeErr == nil {
		dialStart := time.Now()
		c, err = m.dial(e, endpoints, reply.CertFingerprint)
		if err == nil {
			m.log.Info("direct quic dial succeeded", "session_id", e.id, "role", e.role,
				"remote", c.RemoteAddr().String(), "endpoints", len(endpoints),
				"elapsed_ms", time.Since(dialStart).Milliseconds())
		} else {
			m.log.Warn("direct quic dial failed", "session_id", e.id, "role", e.role,
				"endpoints", len(endpoints), "elapsed_ms", time.Since(dialStart).Milliseconds(),
				"error", err)
		}
	} else {
		m.log.Warn("probe failed; direct dial skipped", "session_id", e.id, "role", e.role,
			"error", probeErr)
		err = probeErr
	}

	// Symmetric NAT / blocked UDP fallback: transparently upgrade to end-to-end encrypted QUIC over Relay.
	if err != nil && !isIdentityMismatch(err) && e.ctx.Err() == nil && e.relayEnabled {
		if rd, ok := e.signaler.(RelayDialer); ok {
			m.log.Info("direct UDP punch/dial failed; falling back to QUIC relay", "session_id", e.id,
				"relay_url", e.relayURL, "error", err,
				"total_elapsed_ms", time.Since(start).Milliseconds())
			if rconn, rclean, rerr := m.dialViaRelay(e, rd, reply.CertFingerprint); rerr == nil {
				c = rconn
				relayCleanup = rclean
				err = nil
			} else {
				m.log.Warn("QUIC relay fallback failed", "session_id", e.id, "error", rerr,
					"total_elapsed_ms", time.Since(start).Milliseconds())
			}
		} else {
			m.log.Warn("relay fallback unavailable", "session_id", e.id,
				"reason", "signaler does not implement RelayDialer")
		}
	} else if err != nil && e.relayEnabled && e.ctx.Err() != nil {
		m.log.Debug("relay fallback skipped", "session_id", e.id, "reason", "session canceled")
	} else if err != nil && !e.relayEnabled {
		m.log.Debug("relay fallback skipped", "session_id", e.id, "reason", "relay disabled")
	}
	if err != nil {
		m.finish(e, networkFault(err))
		return
	}
	if relayCleanup != nil {
		defer func() {
			if e.link == nil {
				c.CloseWithError(0, "session ended")
				relayCleanup()
			}
		}()
	} else {
		defer c.CloseWithError(0, "session ended")
	}
	if !m.authorizing(e, c.RemoteAddr()) {
		m.log.Debug("authorization transition rejected", "session_id", e.id,
			"remote", c.RemoteAddr().String())
		if relayCleanup != nil {
			relayCleanup()
		}
		return
	}
	authStart := time.Now()
	ctx, cancel := context.WithTimeout(e.ctx, 6*time.Second)
	link, err := quicx.AuthorizeClient(ctx, c, e.id, e.password, e.viewOnly, m.log)
	cancel()
	if err != nil {
		m.log.Warn("client authorization failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(authStart).Milliseconds(), "error", err)
		if relayCleanup != nil {
			relayCleanup()
		}
		m.finish(e, fault("AUTH_FAILED", err))
		return
	}
	if relayCleanup != nil {
		link.SetCleanup(relayCleanup)
	}
	m.log.Info("session established", "session_id", e.id, "role", e.role,
		"transport", e.transport, "remote", c.RemoteAddr().String(),
		"total_elapsed_ms", time.Since(start).Milliseconds())
	m.connected(e, link)
}

func (m *Manager) dialViaRelay(e *entry, rd RelayDialer, certPin string) (*quic.Conn, func(), error) {
	start := time.Now()
	if err := e.signaler.Send(e.ctx, e.peer, signal.Payload{
		Kind:      "relay",
		SessionID: e.id,
	}); err != nil {
		m.log.Warn("relay request send failed", "session_id", e.id, "error", err,
			"elapsed_ms", time.Since(start).Milliseconds())
		return nil, nil, err
	}
	m.log.Info("relay request sent to peer", "session_id", e.id, "role", e.role, "peer", e.peer)
	rctx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
	defer cancel()
	pc, remote, err := rd.DialRelay(rctx, e.relayURL, e.id, "client", e.peer)
	if err != nil {
		m.log.Warn("relay websocket dial failed", "session_id", e.id, "relay_url", e.relayURL,
			"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
		return nil, nil, err
	}
	m.log.Info("relay websocket connected", "session_id", e.id, "role", e.role,
		"remote", remote.String(), "local", pc.LocalAddr().String(),
		"elapsed_ms", time.Since(start).Milliseconds())
	quicStart := time.Now()
	conn, cleanup, err := e.network.transport.DialPacketConn(rctx, pc, remote, e.id, quicx.PeerIdentity{
		ID:                e.peer,
		DeviceFingerprint: e.devicePin,
		CertFingerprint:   certPin,
	})
	if err != nil {
		m.log.Warn("relay QUIC handshake failed", "session_id", e.id,
			"elapsed_ms", time.Since(quicStart).Milliseconds(), "error", err)
		return nil, nil, err
	}
	m.log.Info("relay QUIC handshake completed", "session_id", e.id,
		"remote", conn.RemoteAddr().String(),
		"elapsed_ms", time.Since(quicStart).Milliseconds(),
		"total_elapsed_ms", time.Since(start).Milliseconds())
	m.mu.Lock()
	e.transport = "relay"
	m.mu.Unlock()
	return conn, cleanup, nil
}

// Happy Eyeballs QUIC dialing: starts IPv6 immediately and staggers IPv4 after 250ms
// so PMTU blackholes on IPv6 never stall connection setup for 2 full seconds.
func (m *Manager) dial(e *entry, endpoints []netip.AddrPort, pin string) (*quic.Conn, error) {
	if len(endpoints) == 0 {
		m.log.Warn("dial skipped", "session_id", e.id, "role", e.role, "reason", "no probe endpoints")
		return nil, punch.ErrEmpty
	}
	var v6, v4 []netip.AddrPort
	for _, a := range endpoints {
		if a.Addr().Is6() {
			v6 = append(v6, a)
		} else {
			v4 = append(v4, a)
		}
	}
	m.log.Info("happy eyeballs dial starting", "session_id", e.id, "role", e.role,
		"endpoints", len(endpoints), "ipv6", len(v6), "ipv4", len(v4),
		"v6_list", addrList(v6), "v4_list", addrList(v4), "stagger_ms", 250)
	peer := quicx.PeerIdentity{ID: e.peer, DeviceFingerprint: e.devicePin, CertFingerprint: pin}
	ctx, cancel := context.WithTimeout(e.ctx, 8*time.Second)
	defer cancel()

	// Single family: dial in order.
	if len(v6) == 0 || len(v4) == 0 {
		c, err := m.dialSequential(ctx, e, endpoints, peer)
		if err != nil {
			m.log.Info("sequential dial finished", "session_id", e.id, "role", e.role,
				"endpoints", len(endpoints), "error", err)
		}
		return c, err
	}

	type dialRes struct {
		conn *quic.Conn
		err  error
	}
	raceCtx, stopRace := context.WithCancel(ctx)
	defer stopRace()
	resCh := make(chan dialRes, 2)
	go func() {
		c, err := m.dialSequential(raceCtx, e, v6, peer)
		resCh <- dialRes{c, err}
	}()
	stagger := time.NewTimer(250 * time.Millisecond)
	defer stagger.Stop()
	v4Started := false
	startV4 := func() {
		if v4Started {
			return
		}
		v4Started = true
		m.log.Debug("happy eyeballs starting ipv4 branch", "session_id", e.id, "endpoints", len(v4),
			"v4_list", addrList(v4))
		go func() {
			c, err := m.dialSequential(raceCtx, e, v4, peer)
			resCh <- dialRes{c, err}
		}()
	}

	var firstErr error
	pending := 1
	for pending > 0 {
		select {
		case <-stagger.C:
			startV4()
			pending++
		case r := <-resCh:
			pending--
			if r.err == nil && r.conn != nil {
				stopRace()
				m.log.Info("happy eyeballs winner", "session_id", e.id, "remote", r.conn.RemoteAddr().String())
				// Drain loser asynchronously if still running so it closes cleanly.
				if pending > 0 {
					go func() {
						if other := <-resCh; other.conn != nil {
							m.log.Debug("happy eyeballs loser closed", "session_id", e.id,
								"remote", other.conn.RemoteAddr().String())
							other.conn.CloseWithError(0, "happy eyeballs lost race")
						}
					}()
				}
				return r.conn, nil
			}
			if isIdentityMismatch(r.err) {
				stopRace()
				m.log.Warn("happy eyeballs stopped", "session_id", e.id, "reason", "peer identity mismatch")
				return nil, quicx.ErrPeerIdentity
			}
			if firstErr == nil {
				firstErr = r.err
			}
			m.log.Debug("happy eyeballs branch failed", "session_id", e.id, "error", r.err)
			if !v4Started {
				stagger.Stop()
				startV4()
				pending++
			}
		case <-ctx.Done():
			stopRace()
			m.log.Info("happy eyeballs context done", "session_id", e.id,
				"first_error", firstErr, "context_error", ctx.Err())
			if firstErr != nil {
				return nil, firstErr
			}
			return nil, ctx.Err()
		}
	}
	return nil, firstErr
}

func (m *Manager) dialSequential(ctx context.Context, e *entry, endpoints []netip.AddrPort, peer quicx.PeerIdentity) (*quic.Conn, error) {
	var last error
	for i, addr := range endpoints {
		start := time.Now()
		attempt, stop := context.WithTimeout(ctx, 2*time.Second)
		c, err := e.network.transport.Dial(attempt, addr, e.id, peer)
		stop()
		if err == nil {
			m.log.Info("sequential dial connected", "session_id", e.id, "addr", addr.String(),
				"attempt", i+1, "of", len(endpoints), "elapsed_ms", time.Since(start).Milliseconds())
			return c, nil
		}
		m.log.Debug("sequential dial attempt failed", "session_id", e.id, "addr", addr.String(),
			"attempt", i+1, "of", len(endpoints), "elapsed_ms", time.Since(start).Milliseconds(),
			"error", err)
		if isIdentityMismatch(err) {
			m.log.Warn("sequential dial stopped", "session_id", e.id, "addr", addr.String(),
				"reason", "peer identity mismatch")
			return nil, quicx.ErrPeerIdentity
		}
		last = err
		if ctx.Err() != nil {
			m.log.Debug("sequential dial canceled", "session_id", e.id, "addr", addr.String(),
				"error", ctx.Err())
			break
		}
	}
	return nil, last
}

func (m *Manager) answer(e *entry, allow quicx.Permission) {
	start := time.Now()
	m.log.Info("answer flow started", "session_id", e.id, "role", e.role, "peer", e.peer,
		"allow_view", allow.View, "allow_control", allow.Control,
		"relay_enabled", e.relayEnabled, "relay_url", e.relayURL,
		"peer_candidates", len(e.initial), "peer_summary", candidateSummary(e.initial))
	local := m.gatherImmediateAndTrickle(e)
	m.log.Info("local candidates", "session_id", e.id, "role", e.role,
		"count", len(local), "summary", candidateSummary(local),
		"gather_ms", time.Since(start).Milliseconds())
	if len(local) == 0 {
		m.finish(e, fault(CandidatesEmpty, punch.ErrEmpty))
		return
	}
	peerID := quicx.PeerIdentity{ID: e.peer, DeviceFingerprint: e.devicePin, CertFingerprint: e.certPin}
	pending, stop := e.network.transport.Expect(e.id, peerID)
	defer stop()
	sendStart := time.Now()
	if err := e.signaler.Send(e.ctx, e.peer, signal.Payload{
		Kind: "answer", SessionID: e.id, CertFingerprint: device.CertFingerprint(m.id.Public), Candidates: local,
	}); err != nil {
		m.log.Warn("answer send failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(sendStart).Milliseconds(), "error", err)
		m.finish(e, fault(signal.ErrorCode(err), err))
		return
	}
	m.log.Info("answer sent", "session_id", e.id, "role", e.role, "peer", e.peer,
		"candidates", len(local), "elapsed_ms", time.Since(sendStart).Milliseconds())

	// Run UDP probing in parallel with pending.Accept so an already-working direct QUIC
	// connection from the caller is accepted immediately and never killed by a missed probe.
	probeCtx, cancelProbe := context.WithCancel(e.ctx)
	defer cancelProbe()
	probeDone := make(chan error, 1)
	go func() {
		_, err := m.probe(probeCtx, e, e.initial)
		probeDone <- err
	}()

	acceptCtx, cancelAccept := context.WithTimeout(e.ctx, 12*time.Second)
	defer cancelAccept()

	h, relayClean, err := m.acceptDirectOrRelay(acceptCtx, e, pending, probeDone, cancelProbe, peerID)
	if err != nil {
		m.log.Warn("host accept failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
		m.finish(e, networkFault(err))
		return
	}
	if relayClean != nil {
		defer func() {
			if e.link == nil {
				h.Close()
				relayClean()
			}
		}()
	} else {
		defer h.Close()
	}
	if !m.authorizing(e, h.RemoteAddr()) {
		if relayClean != nil {
			relayClean()
		}
		return
	}
	authCtx, stopAuth := context.WithTimeout(e.ctx, 6*time.Second)
	authStart := time.Now()
	link, err := quicx.AuthorizeHost(authCtx, h, allow, m.password, m.log)
	stopAuth()
	if err != nil {
		m.log.Warn("host authorization failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(authStart).Milliseconds(), "error", err)
		if relayClean != nil {
			relayClean()
		}
		m.finish(e, fault("AUTH_FAILED", err))
		return
	}
	if relayClean != nil {
		link.SetCleanup(relayClean)
	}
	m.log.Info("session established", "session_id", e.id, "role", e.role,
		"transport", e.transport, "remote", h.RemoteAddr().String(),
		"total_elapsed_ms", time.Since(start).Milliseconds())
	m.connected(e, link)
}

func (m *Manager) acceptDirectOrRelay(
	ctx context.Context,
	e *entry,
	pending *quicx.Expected,
	probeDone <-chan error,
	cancelProbe context.CancelFunc,
	peerID quicx.PeerIdentity,
) (quicx.Handshake, func(), error) {
	type directRes struct {
		h   quicx.Handshake
		err error
	}
	directCtx, cancelDirect := context.WithCancel(ctx)
	defer cancelDirect()
	directCh := make(chan directRes, 1)
	go func() {
		h, err := pending.Accept(directCtx)
		directCh <- directRes{h, err}
	}()

	startRelay := func() (quicx.Handshake, func(), error) {
		cancelProbe()
		rd, ok := e.signaler.(RelayDialer)
		if !ok {
			m.log.Warn("host relay accept unavailable", "session_id", e.id,
				"reason", "signaler does not implement RelayDialer")
			return quicx.Handshake{}, nil, punch.ErrTimeout
		}
		if !e.relayEnabled {
			m.log.Warn("host relay accept unavailable", "session_id", e.id, "reason", "relay disabled")
			return quicx.Handshake{}, nil, punch.ErrTimeout
		}
		start := time.Now()
		m.log.Info("host accepting session over QUIC relay", "session_id", e.id,
			"relay_url", e.relayURL, "peer", e.peer)
		rctx, rcancel := context.WithTimeout(ctx, 10*time.Second)
		defer rcancel()
		pc, _, err := rd.DialRelay(rctx, e.relayURL, e.id, "host", e.peer)
		if err != nil {
			m.log.Warn("host relay websocket dial failed", "session_id", e.id,
				"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
			return quicx.Handshake{}, nil, err
		}
		m.log.Info("host relay websocket connected", "session_id", e.id,
			"local", pc.LocalAddr().String(), "elapsed_ms", time.Since(start).Milliseconds())
		h, clean, err := e.network.transport.AcceptPacketConn(rctx, pc, e.id, peerID)
		if err != nil {
			m.log.Warn("host relay quic accept failed", "session_id", e.id,
				"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
			return quicx.Handshake{}, nil, err
		}
		m.log.Info("host relay quic accepted", "session_id", e.id,
			"elapsed_ms", time.Since(start).Milliseconds())
		cancelDirect()
		m.mu.Lock()
		e.transport = "relay"
		m.mu.Unlock()
		return h, clean, nil
	}

	probeFailed := false
	var probeErr error
	for {
		select {
		case res := <-directCh:
			cancelProbe()
			if res.err == nil {
				m.log.Info("host accepted direct quic handshake", "session_id", e.id,
					"remote", res.h.RemoteAddr().String())
				return res.h, nil, nil
			}
			m.log.Debug("host direct accept failed", "session_id", e.id, "error", res.err,
				"probe_failed", probeFailed)
			if isIdentityMismatch(res.err) {
				m.log.Warn("host direct accept stopped", "session_id", e.id,
					"reason", "peer identity mismatch")
				return quicx.Handshake{}, nil, res.err
			}
			if probeFailed && e.relayEnabled {
				return startRelay()
			}
			return quicx.Handshake{}, nil, res.err
		case <-e.relayReq:
			// Caller explicitly requested relay fallback after direct UDP failed.
			m.log.Info("host received relay request; switching to relay", "session_id", e.id)
			return startRelay()
		case err := <-probeDone:
			probeDone = nil
			if err != nil {
				m.log.Warn("host probe failed", "session_id", e.id, "error", err,
					"relay_enabled", e.relayEnabled)
				probeFailed = true
				probeErr = err
				// Wait briefly for either a direct QUIC handshake (asymmetric probe)
				// or caller's explicit "relay" signal before giving up.
				if !e.relayEnabled {
					// Give asymmetric direct QUIC 1.5s to arrive even if reverse probe missed.
					waitTimer := time.NewTimer(1500 * time.Millisecond)
					select {
					case res := <-directCh:
						waitTimer.Stop()
						m.log.Info("host asymmetric direct accept finished", "session_id", e.id,
							"error", res.err)
						return res.h, nil, res.err
					case <-waitTimer.C:
						m.log.Warn("host asymmetric direct accept timed out", "session_id", e.id,
							"wait_ms", 1500)
						cancelDirect()
						return quicx.Handshake{}, nil, probeErr
					case <-ctx.Done():
						waitTimer.Stop()
						m.log.Debug("host accept canceled during asymmetric wait", "session_id", e.id)
						cancelDirect()
						return quicx.Handshake{}, nil, probeErr
					}
				}
			} else {
				m.log.Info("host probe completed", "session_id", e.id)
			}
		case <-ctx.Done():
			cancelDirect()
			cancelProbe()
			m.log.Info("host accept deadline", "session_id", e.id, "probe_error", probeErr,
				"context_error", ctx.Err())
			if probeErr != nil {
				return quicx.Handshake{}, nil, probeErr
			}
			return quicx.Handshake{}, nil, ctx.Err()
		}
	}
}

func (m *Manager) authorizing(e *entry, addr net.Addr) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	e.addr = addr.String()
	ok := m.move(e, Authorizing, nil, "peer handshake complete; authorizing")
	if !ok {
		m.log.Warn("authorizing transition rejected", "session_id", e.id, "role", e.role,
			"state", e.state, "addr", e.addr)
	}
	return ok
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
