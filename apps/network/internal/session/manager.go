package session

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/relay"
	"nyadesk/net/internal/signal"
)

// approvalTimeout bounds how long the local user has to answer the incoming
// approval popup. It is a variable only so tests can shorten the wait.
var approvalTimeout = 45 * time.Second

const (
	gatherTimeout   = 3 * time.Second
	probeTimeout    = 4 * time.Second
	// hostAcceptTimeout bounds how long the answering side keeps the session
	// expectation open. It has to outlast the caller's answer wait plus its probe
	// round, otherwise a caller whose answer was delayed by a congested signaling
	// channel arrives at a session that has already given up.
	hostAcceptTimeout = 25 * time.Second
	maxSessions       = 8
	inputQueueCap     = 256
	// audioQueueCap bounds per-session audio buffering (4 x 20 ms frames).
	// Overflow drops whole frames; audio never applies backpressure to video.
	audioQueueCap = 4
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

// IncomingSessionEndSink is notified only after an established incoming session
// ends, not when a request is rejected or negotiation fails. It must not block.
type IncomingSessionEndSink interface {
	IncomingSessionEnded()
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
	platform string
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
	peerPlatform                        string
	videoCodecs                         []string
	viewOnly                            bool
	controlRevoked                      atomic.Bool // 任一端撤销键鼠后输入双向停发，仅保留画面
	lastForceIDR                        time.Time   // 观看向关键帧请求限频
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
	approvalDecided                     chan struct{} // closed once the local approval decision is made; wakes awaitApproval
	uiNotified                          bool
	desktopAuth                         bool // the local host must obtain native permission
	desktopControl                      bool // settings ceiling for this offer
	localApproval                       *quicx.Permission
	link                                *quicx.Session
	video                               chan []byte
	audio                               chan []byte
	audioDropped                        atomic.Uint64
	audioOff                            atomic.Bool // audio stream failed; drop frames, keep the session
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
	SessionID    string     `json:"session_id"`
	RequestID    string     `json:"request_id,omitempty"`
	Role         string     `json:"role,omitempty"`
	State        State      `json:"state"`
	Transport    string     `json:"transport"`
	Addr         string     `json:"addr,omitempty"`
	VideoCodecs  []string   `json:"video_codecs,omitempty"`
	PeerPlatform string     `json:"peer_platform,omitempty"`
	Error        *ipc.Fault `json:"error,omitempty"`
	Recoverable  bool       `json:"recoverable,omitempty"`
}

// SetLocalPlatform records the friendly platform name this process announces
// to controllers in auth_ok (protocol.md §4).
func (m *Manager) SetLocalPlatform(platform string) {
	m.mu.Lock()
	m.platform = platform
	m.mu.Unlock()
}

func (m *Manager) localPlatform() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.platform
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
// NetworkReplaceable reports whether ReplaceNetwork can currently accept a new
// path. Callers use it to fail before persisting settings that could not be applied.
func (m *Manager) NetworkReplaceable() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return !m.stopped && m.ctx.Err() == nil
}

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
	e.audio = make(chan []byte, audioQueueCap)
	e.input = make(chan queuedInput, inputQueueCap)
	e.mouseNotify = make(chan struct{}, 1)
	e.approvalDecided = make(chan struct{})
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
	if e.role == ipc.UI {
		// Only the controlling side learns which platform it is driving (the
		// host decides whether to show mobile navigation keys).
		ev.PeerPlatform = e.peerPlatform
	}
	if to == Connected && e.role == ipc.UI {
		ev.VideoCodecs = e.videoCodecs
	}
	m.sink.Event(e.role, "session.state", ev)
	// A controlled machine must see every session that actually comes up,
	// whether the user approved it by hand or auto_accept waved it through.
	// uiNotified only tracks whether an approval popup was ever raised, so
	// keying off it left auto-accepted sessions completely invisible on the
	// host UI. Connecting and Authorizing stay internal to the host process.
	if e.role == ipc.Host && (to == Connected || to == Closed || to == Failed) {
		m.sink.Event(ipc.UI, "session.state", ev)
		if from == Connected && (to == Closed || to == Failed) {
			if sink, ok := m.sink.(IncomingSessionEndSink); ok {
				sink.IncomingSessionEnded()
			}
		}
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

// Approve records the choice of the local UI. During native desktop
// authorization, it does not answer the peer or open a QUIC session.
func (m *Manager) Approve(id string, allow quicx.Permission) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	e := m.sessions[id]
	if !allow.View || e == nil || e.role != ipc.Host || e.state != Connecting ||
		e.approval || !e.uiNotified || e.localApproval != nil {
		return errors.New("no incoming session awaiting approval")
	}
	// The local settings ceiling applies on every platform: an approval can
	// narrow the grant but never widen a view-only policy to keyboard/mouse
	// control, even where native desktop authorization is not required.
	allow.Control = allow.Control && e.desktopControl
	if e.desktopAuth {
		e.localApproval = &allow
		// The local popup has been answered. The generic awaitApproval timer
		// exists to time out that popup only; it must never reject a session
		// the user already approved while the native desktop prompt is pending.
		e.decideApprovalLocked()
	}
	// Queue this before starting negotiation: the Windows host needs the
	// approval event to match subsequent state/permission notifications.
	m.sink.Event(ipc.Host, "session.approved", map[string]any{"session_id": id, "allow": allow})
	if e.desktopAuth {
		m.sink.Event(ipc.UI, "session.waiting_desktop", map[string]string{"session_id": id})
		return nil
	}
	m.acceptLocked(e, allow)
	return nil
}

// Accept is the host's final authorization, not the UI's approval.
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
	// Final control permission is the intersection of the local settings
	// ceiling, the local approval and (where required) the native desktop grant.
	allow.Control = allow.Control && e.desktopControl
	if e.desktopAuth {
		if e.localApproval == nil {
			return errors.New("local UI approval is required")
		}
		allow.Control = allow.Control && e.localApproval.Control
	}
	m.acceptLocked(e, allow)
	return nil
}

func (m *Manager) acceptLocked(e *entry, allow quicx.Permission) {
	e.approval = true
	e.decideApprovalLocked()
	m.runNegotiation(e, func() { m.answer(e, allow) })
}

// decideApprovalLocked records that the local approval decision is made so
// awaitApproval stops waiting and returns. Caller holds m.mu.
func (e *entry) decideApprovalLocked() {
	if e.approvalDecided == nil {
		return
	}
	select {
	case <-e.approvalDecided:
	default:
		close(e.approvalDecided)
	}
}

func (m *Manager) Reject(id, reason string) error {
	m.mu.Lock()
	e := m.sessions[id]
	if e == nil || e.role != ipc.Host || e.approval || e.localApproval != nil || e.state != Connecting {
		m.mu.Unlock()
		return errors.New("no incoming session awaiting approval")
	}
	e.approval = true
	e.decideApprovalLocked()
	m.finishLocked(e, fault("SIGNAL_REJECTED", errors.New(reason)))
	m.mu.Unlock()
	return e.signaler.Send(m.ctx, e.peer, signal.Payload{Kind: "reject", SessionID: e.id, Reason: reason})
}

func (m *Manager) awaitApproval(e *entry) {
	timer := time.NewTimer(approvalTimeout)
	defer timer.Stop()
	select {
	case <-e.ctx.Done():
	case <-e.approvalDecided:
		// The local user (or the host's Accept) decided; nothing to time out.
	case <-timer.C:
		// Re-check under m.mu: an Approve/Accept that won the race clears this.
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
		if e.role == role || (role == ipc.UI && e.desktopAuth) {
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

func fault(code string, err error) *ipc.Fault { return &ipc.Fault{Code: code, Message: err.Error()} }
