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

const (
	UI           = "ui"
	Host         = "host"
	controlQueue = 256
	mediaQueue   = 8
	controlBufSz = 16 << 10
	mediaBufSz   = 128 << 10
	maxPeers     = 32
	// peerRejectLogEvery rate-limits rejection logs so a connect flood cannot
	// fill the daemon log.
	peerRejectLogEvery = 10 * time.Second
)

type Server struct {
	cancel        context.CancelFunc
	ioTimeout     time.Duration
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
	}
	s.wg.Add(2)
	context.AfterFunc(ctx, s.stop)
	go s.accept(ctx, a, false)
	go s.accept(ctx, b, true)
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
		slog.Debug("ipc peer accepted", "media", media, "remote", c.RemoteAddr())
		s.mu.Lock()
		if s.closed || len(s.peers) >= maxPeers {
			s.mu.Unlock()
			p.close()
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
		slog.Warn("ipc peer rejected", "remote", c.RemoteAddr(), "error", reason,
			"suppressed", count-1)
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
