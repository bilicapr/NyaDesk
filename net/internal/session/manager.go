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
	id                                  string
	number                              uint64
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
	Role        string     `json:"role,omitempty"`
	State       State      `json:"state"`
	Transport   string     `json:"transport"`
	Addr        string     `json:"addr,omitempty"`
	Error       *ipc.Fault `json:"error,omitempty"`
	Recoverable bool       `json:"recoverable,omitempty"`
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
	attrs := []any{"session_id", e.id, "role", e.role, "state", to, "transport", e.transport}
	if e.addr != "" {
		attrs = append(attrs, "addr", e.addr)
	}
	if failure != nil {
		attrs = append(attrs, "code", failure.Code, "error", failure.Message)
	}
	m.log.Info("session state", attrs...)
	recoverable := failure != nil && (failure.Code == NetworkLost || failure.Code == WriteTimeout || failure.Code == ProbeTimeout)
	ev := stateEvent{SessionID: e.id, Role: e.role, State: to, Transport: e.transport, Addr: e.addr, Error: failure, Recoverable: recoverable}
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
		m.move(e, Closed, nil)
	} else {
		m.move(e, Failed, failure)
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
}

// StartOption configures optional parameters such as relay fallback for Start.
type StartOption struct {
	RelayEnabled bool
	RelayURL     string
}

func (m *Manager) Start(s Signaler, peer, pin, password, mode, pairingCode, fromName, fromPlatform string, stun []string, opts ...StartOption) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	number, id := newID()
	relayEnabled := true
	relayURL := ""
	if len(opts) > 0 {
		relayEnabled = opts[0].RelayEnabled
		relayURL = opts[0].RelayURL
	}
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
		relayEnabled: relayEnabled,
		relayURL:     relayURL,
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
	RelayEnabled      bool
	RelayURL          string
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
	case "relay":
		if e == nil || e.state != Connecting {
			return ""
		}
		select {
		case e.relayReq <- struct{}{}:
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
	trickle := func(c signal.Candidate) {
		cand := c
		_ = e.signaler.Send(e.ctx, e.peer, signal.Payload{
			Kind:      "candidate",
			SessionID: e.id,
			Candidate: &cand,
		})
	}
	local := m.sockets.GatherStream(e.ctx, e.stun, trickle)
	if len(local) == 0 {
		ctx, cancel := context.WithTimeout(e.ctx, gatherTimeout)
		defer cancel()
		local = m.sockets.Gather(ctx, e.stun)
	} else if len(e.stun) > 0 && !hasSrflx(local) {
		// GatherStream returns host candidates immediately and refreshes STUN in
		// the background. The first session after start-up has no cached mapping
		// yet, so its offer/answer would carry only private addresses the peer
		// can never reach, and it falls back to relay. Wait briefly for srflx.
		ctx, cancel := context.WithTimeout(e.ctx, stunWaitForCandidates)
		defer cancel()
		if refreshed := m.sockets.Gather(ctx, e.stun); len(refreshed) > 0 {
			local = refreshed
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
	pctx, cancel := context.WithTimeout(ctx, probeTimeout)
	defer cancel()
	m.log.Info("peer candidates", "session_id", e.id, "role", e.role,
		"count", len(candidates), "summary", candidateSummary(candidates))
	endpoints, err := m.sockets.Probe(pctx, e.number, candidates, e.updates)
	if err == nil {
		m.log.Info("udp probes received", "session_id", e.id, "role", e.role,
			"candidates", len(endpoints), "endpoints", addrList(endpoints))
	} else {
		m.log.Info("udp probes failed", "session_id", e.id, "role", e.role, "error", err)
	}
	return endpoints, err
}

func (m *Manager) offer(e *entry) {
	local := m.gatherImmediateAndTrickle(e)
	m.log.Info("local candidates", "session_id", e.id, "role", e.role,
		"count", len(local), "summary", candidateSummary(local))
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

	var (
		c            *quic.Conn
		relayCleanup func()
		err          error
	)
	endpoints, probeErr := m.probe(e.ctx, e, reply.Candidates)
	if probeErr == nil {
		c, err = m.dial(e, endpoints, reply.CertFingerprint)
	} else {
		err = probeErr
	}

	// Symmetric NAT / blocked UDP fallback: transparently upgrade to end-to-end encrypted QUIC over Relay.
	if err != nil && !isIdentityMismatch(err) && e.ctx.Err() == nil && e.relayEnabled {
		if rd, ok := e.signaler.(RelayDialer); ok {
			m.log.Info("direct UDP punch/dial failed; falling back to QUIC relay", "session_id", e.id, "error", err)
			if rconn, rclean, rerr := m.dialViaRelay(e, rd, reply.CertFingerprint); rerr == nil {
				c = rconn
				relayCleanup = rclean
				err = nil
			} else {
				m.log.Warn("QUIC relay fallback failed", "session_id", e.id, "error", rerr)
			}
		}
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
		if relayCleanup != nil {
			relayCleanup()
		}
		return
	}
	ctx, cancel := context.WithTimeout(e.ctx, 6*time.Second)
	link, err := quicx.AuthorizeClient(ctx, c, e.id, e.password, e.viewOnly)
	cancel()
	if err != nil {
		if relayCleanup != nil {
			relayCleanup()
		}
		m.finish(e, fault("AUTH_FAILED", err))
		return
	}
	if relayCleanup != nil {
		link.SetCleanup(relayCleanup)
	}
	m.connected(e, link)
}

func (m *Manager) dialViaRelay(e *entry, rd RelayDialer, certPin string) (*quic.Conn, func(), error) {
	if err := e.signaler.Send(e.ctx, e.peer, signal.Payload{
		Kind:      "relay",
		SessionID: e.id,
	}); err != nil {
		return nil, nil, err
	}
	rctx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
	defer cancel()
	pc, remote, err := rd.DialRelay(rctx, e.relayURL, e.id, "client", e.peer)
	if err != nil {
		return nil, nil, err
	}
	conn, cleanup, err := m.transport.DialPacketConn(rctx, pc, remote, e.id, quicx.PeerIdentity{
		ID:                e.peer,
		DeviceFingerprint: e.devicePin,
		CertFingerprint:   certPin,
	})
	if err != nil {
		return nil, nil, err
	}
	m.mu.Lock()
	e.transport = "relay"
	m.mu.Unlock()
	return conn, cleanup, nil
}

// Happy Eyeballs QUIC dialing: starts IPv6 immediately and staggers IPv4 after 250ms
// so PMTU blackholes on IPv6 never stall connection setup for 2 full seconds.
func (m *Manager) dial(e *entry, endpoints []netip.AddrPort, pin string) (*quic.Conn, error) {
	if len(endpoints) == 0 {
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
	peer := quicx.PeerIdentity{ID: e.peer, DeviceFingerprint: e.devicePin, CertFingerprint: pin}
	ctx, cancel := context.WithTimeout(e.ctx, 8*time.Second)
	defer cancel()

	// Single family: dial in order.
	if len(v6) == 0 || len(v4) == 0 {
		return m.dialSequential(ctx, e.id, endpoints, peer)
	}

	type dialRes struct {
		conn *quic.Conn
		err  error
	}
	raceCtx, stopRace := context.WithCancel(ctx)
	defer stopRace()
	resCh := make(chan dialRes, 2)
	go func() {
		c, err := m.dialSequential(raceCtx, e.id, v6, peer)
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
		go func() {
			c, err := m.dialSequential(raceCtx, e.id, v4, peer)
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
				// Drain loser asynchronously if still running so it closes cleanly.
				if pending > 0 {
					go func() {
						if other := <-resCh; other.conn != nil {
							other.conn.CloseWithError(0, "happy eyeballs lost race")
						}
					}()
				}
				return r.conn, nil
			}
			if isIdentityMismatch(r.err) {
				stopRace()
				return nil, quicx.ErrPeerIdentity
			}
			if firstErr == nil {
				firstErr = r.err
			}
			if !v4Started {
				stagger.Stop()
				startV4()
				pending++
			}
		case <-ctx.Done():
			stopRace()
			if firstErr != nil {
				return nil, firstErr
			}
			return nil, ctx.Err()
		}
	}
	return nil, firstErr
}

func (m *Manager) dialSequential(ctx context.Context, sessionID string, endpoints []netip.AddrPort, peer quicx.PeerIdentity) (*quic.Conn, error) {
	var last error
	for _, addr := range endpoints {
		attempt, stop := context.WithTimeout(ctx, 2*time.Second)
		c, err := m.transport.Dial(attempt, addr, sessionID, peer)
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
	local := m.gatherImmediateAndTrickle(e)
	m.log.Info("local candidates", "session_id", e.id, "role", e.role,
		"count", len(local), "summary", candidateSummary(local))
	if len(local) == 0 {
		m.finish(e, fault(CandidatesEmpty, punch.ErrEmpty))
		return
	}
	peerID := quicx.PeerIdentity{ID: e.peer, DeviceFingerprint: e.devicePin, CertFingerprint: e.certPin}
	pending, stop := m.transport.Expect(e.id, peerID)
	defer stop()
	if err := e.signaler.Send(e.ctx, e.peer, signal.Payload{
		Kind: "answer", SessionID: e.id, CertFingerprint: device.CertFingerprint(m.id.Public), Candidates: local,
	}); err != nil {
		m.finish(e, fault(signal.ErrorCode(err), err))
		return
	}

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
	link, err := quicx.AuthorizeHost(authCtx, h, allow, m.password)
	stopAuth()
	if err != nil {
		if relayClean != nil {
			relayClean()
		}
		m.finish(e, fault("AUTH_FAILED", err))
		return
	}
	if relayClean != nil {
		link.SetCleanup(relayClean)
	}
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
		if !ok || !e.relayEnabled {
			return quicx.Handshake{}, nil, punch.ErrTimeout
		}
		m.log.Info("host accepting session over QUIC relay", "session_id", e.id)
		rctx, rcancel := context.WithTimeout(ctx, 10*time.Second)
		defer rcancel()
		pc, _, err := rd.DialRelay(rctx, e.relayURL, e.id, "host", e.peer)
		if err != nil {
			return quicx.Handshake{}, nil, err
		}
		h, clean, err := m.transport.AcceptPacketConn(rctx, pc, e.id, peerID)
		if err != nil {
			return quicx.Handshake{}, nil, err
		}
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
				return res.h, nil, nil
			}
			if isIdentityMismatch(res.err) {
				return quicx.Handshake{}, nil, res.err
			}
			if probeFailed && e.relayEnabled {
				return startRelay()
			}
			return quicx.Handshake{}, nil, res.err
		case <-e.relayReq:
			// Caller explicitly requested relay fallback after direct UDP failed.
			return startRelay()
		case err := <-probeDone:
			probeDone = nil
			if err != nil {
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
						return res.h, nil, res.err
					case <-waitTimer.C:
						cancelDirect()
						return quicx.Handshake{}, nil, probeErr
					case <-ctx.Done():
						waitTimer.Stop()
						cancelDirect()
						return quicx.Handshake{}, nil, probeErr
					}
				}
			}
		case <-ctx.Done():
			cancelDirect()
			cancelProbe()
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
