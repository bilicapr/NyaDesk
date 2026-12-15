package ipc

import (
	"context"
	"errors"
	"log/slog"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"nyadesk/net/internal/config"
)

// defaultPeerIdleTimeout closes peers that exchanged no traffic at all for
// this long (abandoned connections). It is a variable so tests can shorten it.
var defaultPeerIdleTimeout = 10 * time.Minute

// minControlEvictIdle is how long an existing control peer must have been
// silent before an over-quota handshake may replace it. The UI polls every
// 5s, so a live client stays well below this threshold; a variable so tests
// can shorten it.
var minControlEvictIdle = 30 * time.Second

const (
	UI           = "ui"
	Host         = "host"
	controlQueue = 256
	mediaQueue   = 8
	controlBufSz = 16 << 10
	mediaBufSz   = 128 << 10
	// Control peers are bounded per role, separately from the read-only media
	// pipes. A stale connection can therefore never exhaust the slots a fresh
	// UI or host needs.
	maxControlPeersPerRole = 2
	maxMediaPeers          = 8
	maxPeers               = maxControlPeersPerRole*2 + maxMediaPeers
	// peerRejectLogEvery rate-limits rejection logs so a connect flood cannot
	// fill the daemon log.
	peerRejectLogEvery = 10 * time.Second
)

type Server struct {
	cancel        context.CancelFunc
	ioTimeout     time.Duration
	idleTimeout   time.Duration
	uiLifecycle   sync.Mutex
	hostLifecycle sync.Mutex
	profile       string
	handler       Handler
	dropHandler   VideoDropHandler
	listeners     []net.Listener
	mu            sync.Mutex
	peers         map[*peer]struct{}
	hostControls  atomic.Int32
	uiControls    atomic.Int32
	closed        bool
	wg            sync.WaitGroup
	verifyPeers   bool
	rejectMu      sync.Mutex
	rejectLast    time.Time
	rejectCount   uint64
	Dropped       atomic.Uint64
	// EventDropped counts outbound events discarded for exceeding the control
	// frame budget, so oversized peer-controlled payloads never close a pipe.
	EventDropped atomic.Uint64
}

func Start(ctx context.Context, profile string, handler Handler) (*Server, error) {
	return start(ctx, profile, handler, 5*time.Second)
}

func start(ctx context.Context, profile string, handler Handler, ioTimeout time.Duration) (*Server, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if handler == nil {
		return nil, errors.New("missing IPC handler")
	}
	if !config.ValidProfile(profile) {
		return nil, errors.New("invalid IPC profile")
	}
	control, media := endpoints(profile)
	a, err := listen(control, false)
	if err != nil {
		return nil, err
	}
	b, err := listen(media, true)
	if err != nil {
		a.Close()
		return nil, err
	}
	ctx, cancel := context.WithCancel(ctx)
	dh, _ := handler.(VideoDropHandler)
	s := &Server{
		cancel: cancel, ioTimeout: ioTimeout, profile: profile, handler: handler,
		dropHandler: dh, listeners: []net.Listener{a, b}, peers: make(map[*peer]struct{}),
		verifyPeers: !peerVerificationDisabled(),
		idleTimeout: defaultPeerIdleTimeout,
	}
	s.wg.Add(3)
	context.AfterFunc(ctx, s.stop)
	go s.accept(ctx, a, false)
	go s.accept(ctx, b, true)
	go s.reapIdle(ctx)
	return s, nil
}

func Dial(ctx context.Context, profile string, media bool) (net.Conn, error) {
	if !config.ValidProfile(profile) {
		return nil, errors.New("invalid IPC profile")
	}
	a, b := endpoints(profile)
	if media {
		return dial(ctx, b)
	}
	return dial(ctx, a)
}

func (s *Server) Close() {
	s.stop()
	s.wg.Wait()
}

// stop is also triggered by the service context. Do not wait here: a peer
// needs to observe cancellation before the reader goroutine can exit.
func (s *Server) stop() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	s.closed = true
	s.cancel()
	for _, l := range s.listeners {
		_ = l.Close()
	}
	for p := range s.peers {
		p.close()
	}
}

func (s *Server) accept(ctx context.Context, l net.Listener, media bool) {
	defer s.wg.Done()
	for {
		c, err := l.Accept()
		if err != nil {
			return
		}
		// Authenticate the local process before reading a single byte: any
		// same-user process could otherwise claim the ui role over this pipe.
		if s.verifyPeers {
			if err := verifyPeerProcess(c); err != nil {
				s.rejectPeer(c, err)
				continue
			}
		}
		capacity := controlQueue
		if media {
			capacity = mediaQueue
		}
		peerCtx, cancel := context.WithCancel(ctx)
		p := &peer{
			ctx: peerCtx, cancel: cancel,
			conn:        c,
			media:       media,
			queue:       make(chan frame, capacity),
			mouseNotify: make(chan struct{}, 1),
			done:        make(chan struct{}),
		}
		p.lastSeen.Store(time.Now().UnixNano())
		slog.Debug("ipc peer accepted", "media", media, "remote", c.RemoteAddr())
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			p.close()
			continue
		}
		if reason := s.admitLocked(media); reason != "" {
			s.mu.Unlock()
			p.close()
			s.logReject(c.RemoteAddr(), errors.New(reason))
			continue
		}
		s.peers[p] = struct{}{}
		s.wg.Add(2)
		s.mu.Unlock()
		go s.read(p)
		go s.write(p)
	}
}

// rejectPeer closes a connection that failed process authentication and logs
// at most one warning per peerRejectLogEvery window.
func (s *Server) rejectPeer(c net.Conn, reason error) {
	_ = c.Close()
	s.logReject(c.RemoteAddr(), reason)
}

// logReject rate-limits admission rejection logs so a connect flood cannot
// fill the daemon log.
func (s *Server) logReject(remote net.Addr, reason error) {
	s.rejectMu.Lock()
	s.rejectCount++
	count := s.rejectCount
	now := time.Now()
	logIt := now.Sub(s.rejectLast) >= peerRejectLogEvery
	if logIt {
		s.rejectLast = now
		s.rejectCount = 0
	}
	s.rejectMu.Unlock()
	if logIt {
		slog.Warn("ipc peer rejected", "remote", remote, "error", reason,
			"suppressed", count-1)
	}
}

// admitLocked applies the global and per-class admission limits. A full media
// class replaces its least recently active pipe (read-only, so an old idle
// pipe is stale by definition) instead of refusing the new viewer.
func (s *Server) admitLocked(media bool) string {
	if len(s.peers) >= maxPeers {
		// Media pipes are read-only replacements; reclaim the oldest one so a
		// saturated table can never lock out a fresh control or media peer.
		oldest := s.oldestMediaPeerLocked()
		if oldest == nil {
			return "IPC peer limit reached"
		}
		oldest.close()
	}
	if !media {
		// Per-role control quotas are enforced at handshake, where the role
		// is known and an over-quota peer can receive an explicit PEER_LIMIT.
		return ""
	}
	if s.mediaPeersLocked() >= maxMediaPeers {
		if oldest := s.oldestMediaPeerLocked(); oldest != nil {
			oldest.close()
			return ""
		}
		return "IPC media peer limit reached"
	}
	return ""
}

func (s *Server) controlPeersLocked(role string) int {
	n := 0
	for p := range s.peers {
		if !p.media && p.role == role {
			n++
		}
	}
	return n
}

func (s *Server) mediaPeersLocked() int {
	n := 0
	for p := range s.peers {
		if p.media {
			n++
		}
	}
	return n
}

func (s *Server) oldestControlPeerLocked(role string) *peer {
	var oldest *peer
	var oldestSeen int64
	for p := range s.peers {
		if p.media || p.role != role {
			continue
		}
		seen := p.lastSeen.Load()
		if oldest == nil || seen < oldestSeen {
			oldest, oldestSeen = p, seen
		}
	}
	return oldest
}

func (s *Server) oldestMediaPeerLocked() *peer {
	var oldest *peer
	var oldestSeen int64
	for p := range s.peers {
		if !p.media {
			continue
		}
		seen := p.lastSeen.Load()
		if oldest == nil || seen < oldestSeen {
			oldest, oldestSeen = p, seen
		}
	}
	return oldest
}

// reapIdle closes peers that have neither sent nor received a frame for the
// idle timeout. Legitimate idle links survive until then; abandoned pipes and
// slots held by a stalled client are reclaimed without waiting for pressure.
func (s *Server) reapIdle(ctx context.Context) {
	defer s.wg.Done()
	timeout := s.idleTimeout
	if timeout <= 0 {
		return
	}
	interval := timeout / 4
	if interval < 10*time.Millisecond {
		interval = 10 * time.Millisecond
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-ticker.C:
			s.mu.Lock()
			for p := range s.peers {
				if now.Sub(time.Unix(0, p.lastSeen.Load())) <= timeout {
					continue
				}
				slog.Info("closing idle IPC peer", "media", p.media, "role", p.role,
					"idle", now.Sub(time.Unix(0, p.lastSeen.Load())).Round(time.Millisecond))
				p.close()
			}
			s.mu.Unlock()
		}
	}
}

func (s *Server) adjustControlCount(role string, delta int32) {
	switch role {
	case Host:
		s.hostControls.Add(delta)
	case UI:
		s.uiControls.Add(delta)
	}
}

func (s *Server) roleLifecycle(role string) *sync.Mutex {
	if role == Host {
		return &s.hostLifecycle
	}
	return &s.uiLifecycle
}

func (s *Server) remove(p *peer) {
	if !p.media && p.role != "" {
		// Serialize a last-disconnect notification with new handshakes for
		// that role; never hold the broadcast lock during handler callbacks.
		guard := s.roleLifecycle(p.role)
		guard.Lock()
		defer guard.Unlock()
	}
	s.mu.Lock()
	delete(s.peers, p)
	if !p.media && p.role != "" {
		s.adjustControlCount(p.role, -1)
	}
	last := !p.media && p.role != "" && !s.hasControlLocked(p.role)
	s.mu.Unlock()
	if last {
		s.handler.Disconnected(p.role)
	}
}

// HasRole reports whether at least one control peer for role is connected.
func (s *Server) HasRole(role string) bool {
	return s.hasControl(role)
}

func (s *Server) hasControl(role string) bool {
	switch role {
	case Host:
		return s.hostControls.Load() > 0
	case UI:
		return s.uiControls.Load() > 0
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.hasControlLocked(role)
}

func (s *Server) hasControlLocked(role string) bool {
	for p := range s.peers {
		if p.role == role && !p.media {
			return true
		}
	}
	return false
}
