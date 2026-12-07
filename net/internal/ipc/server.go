package ipc

import (
	"bufio"
	"context"
	"encoding/json"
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
)

var ioTimeout = 5 * time.Second

// VideoDropHandler is an optional interface implemented by Handler to receive
// notifications when an outgoing IPC video frame is dropped due to a full queue.
type VideoDropHandler interface {
	VideoDropped(role string, data []byte)
}

type Fault struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (f *Fault) Error() string { return f.Code + ": " + f.Message }

type Request struct {
	ID     string          `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

type Response struct {
	ID     string `json:"id"`
	OK     bool   `json:"ok"`
	Result any    `json:"result,omitempty"`
	Error  *Fault `json:"error,omitempty"`
}

type Handler interface {
	Call(context.Context, string, Request) (any, *Fault)
	Frame(string, byte, []byte)
	Disconnected(string)
}

type frame struct {
	kind byte
	data []byte
}

type peer struct {
	conn        net.Conn
	media       bool
	role        string // accessed under Server.mu
	queue       chan frame
	mouseMu     sync.Mutex
	latestMouse []byte
	mouseNotify chan struct{}
	done        chan struct{}
	once        sync.Once
}

func (p *peer) close() { p.once.Do(func() { close(p.done); p.conn.Close() }) }

func (p *peer) send(kind byte, data []byte) bool {
	select {
	case <-p.done:
		return false
	case p.queue <- frame{kind, data}:
		return true
	default:
		// Never instantaneously kill the control/host pipe on transient burst overload:
		// truly dead pipes are already reaped by Server.write's 5s write deadline.
		return false
	}
}

func (p *peer) sendCoalesced(data []byte) bool {
	select {
	case <-p.done:
		return false
	default:
	}
	p.mouseMu.Lock()
	p.latestMouse = data
	p.mouseMu.Unlock()
	select {
	case p.mouseNotify <- struct{}{}:
	default:
	}
	return true
}

func (p *peer) takeMouse() []byte {
	p.mouseMu.Lock()
	d := p.latestMouse
	p.latestMouse = nil
	p.mouseMu.Unlock()
	return d
}

type Server struct {
	profile      string
	handler      Handler
	dropHandler  VideoDropHandler
	listeners    []net.Listener
	mu           sync.Mutex
	peers        map[*peer]struct{}
	hostControls atomic.Int32
	uiControls   atomic.Int32
	closed       bool
	wg           sync.WaitGroup
	Dropped      atomic.Uint64
}

func Start(ctx context.Context, profile string, handler Handler) (*Server, error) {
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
	dh, _ := handler.(VideoDropHandler)
	s := &Server{profile: profile, handler: handler, dropHandler: dh, listeners: []net.Listener{a, b}, peers: make(map[*peer]struct{})}
	s.wg.Add(2)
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
	s.mu.Lock()
	s.closed = true
	for _, l := range s.listeners {
		l.Close()
	}
	for p := range s.peers {
		p.close()
	}
	s.mu.Unlock()
	s.wg.Wait()
}

func (s *Server) accept(ctx context.Context, l net.Listener, media bool) {
	defer s.wg.Done()
	for {
		c, err := l.Accept()
		if err != nil {
			return
		}
		capacity := controlQueue
		if media {
			capacity = mediaQueue
		}
		p := &peer{
			conn:        c,
			media:       media,
			queue:       make(chan frame, capacity),
			mouseNotify: make(chan struct{}, 1),
			done:        make(chan struct{}),
		}
		slog.Debug("ipc peer accepted", "media", media, "remote", c.RemoteAddr())
		s.mu.Lock()
		if s.closed || len(s.peers) >= 32 {
			s.mu.Unlock()
			p.close()
			continue
		}
		s.peers[p] = struct{}{}
		s.wg.Add(2)
		s.mu.Unlock()
		go s.read(ctx, p)
		go s.write(p)
	}
}

func (s *Server) write(p *peer) {
	defer s.wg.Done()
	defer p.close()
	bufSz := controlBufSz
	if p.media {
		bufSz = mediaBufSz
	}
	bw := bufio.NewWriterSize(p.conn, bufSz)
	writeAndFlush := func(firstKind byte, firstData []byte) error {
		if err := p.conn.SetWriteDeadline(time.Now().Add(ioTimeout)); err != nil {
			return err
		}
		if err := WriteFrame(bw, firstKind, firstData); err != nil {
			return err
		}
		// Coalesce immediately available queued frames into one buffered flush.
		for i := 0; i < 15; i++ {
			select {
			case f := <-p.queue:
				if err := WriteFrame(bw, f.kind, f.data); err != nil {
					return err
				}
			default:
				if !p.media {
					if m := p.takeMouse(); m != nil {
						if err := WriteFrame(bw, Input, m); err != nil {
							return err
						}
					}
				}
				return bw.Flush()
			}
		}
		return bw.Flush()
	}
	for {
		select {
		case <-p.done:
			return
		case f := <-p.queue:
			if err := writeAndFlush(f.kind, f.data); err != nil {
				slog.Debug("ipc write failed", "media", p.media, "kind", f.kind, "error", err)
				return
			}
		case <-p.mouseNotify:
			if m := p.takeMouse(); m != nil {
				if err := writeAndFlush(Input, m); err != nil {
					slog.Debug("ipc mouse write failed", "error", err)
					return
				}
			}
		}
	}
}

func writeFrame(conn net.Conn, kind byte, data []byte) error {
	if err := conn.SetWriteDeadline(time.Now().Add(ioTimeout)); err != nil {
		return err
	}
	return WriteFrame(conn, kind, data)
}

func (s *Server) adjustControlCount(role string, delta int32) {
	switch role {
	case Host:
		s.hostControls.Add(delta)
	case UI:
		s.uiControls.Add(delta)
	}
}

func (s *Server) read(ctx context.Context, p *peer) {
	defer s.wg.Done()
	defer s.remove(p)
	defer p.close()
	bufSz := controlBufSz
	if p.media {
		bufSz = mediaBufSz
	}
	r := bufio.NewReaderSize(p.conn, bufSz)
	p.conn.SetReadDeadline(time.Now().Add(ioTimeout))
	kind, data, err := ReadFrame(r)
	if err != nil || kind != Control {
		slog.Debug("ipc handshake read failed", "media", p.media, "kind", kind, "error", err)
		return
	}
	var req Request
	if json.Unmarshal(data, &req) != nil || req.ID == "" {
		slog.Debug("ipc handshake malformed", "media", p.media)
		return
	}
	var hello struct {
		Role    string `json:"role"`
		Profile string `json:"profile"`
		Proto   int    `json:"proto"`
	}
	method := "hello"
	if p.media {
		method = "media.hello"
	}
	var result any
	var fault *Fault
	switch {
	case req.Method != method || json.Unmarshal(req.Params, &hello) != nil || (hello.Role != UI && hello.Role != Host):
		fault = &Fault{"AUTH_FAILED", method + " with a valid role is required"}
	case !p.media && hello.Proto != 1:
		fault = &Fault{"PROTO_UNSUPPORTED", "expected protocol 1"}
	case !p.media && hello.Profile != s.profile:
		fault = &Fault{"AUTH_FAILED", "IPC profile mismatch"}
	case !p.media:
		result, fault = s.handler.Call(ctx, hello.Role, req)
	}
	b, err := json.Marshal(Response{ID: req.ID, OK: fault == nil, Result: result, Error: fault})
	if err != nil {
		return
	}
	if fault != nil {
		slog.Debug("ipc handshake rejected", "media", p.media, "fault", fault.Code)
		_ = writeFrame(p.conn, Control, b)
		return
	}
	// Queue the successful handshake before making the peer visible to broadcasts.
	s.mu.Lock()
	attached := p.send(Control, b)
	if attached {
		p.role = hello.Role
		if !p.media {
			s.adjustControlCount(hello.Role, 1)
		}
	}
	s.mu.Unlock()
	if !attached {
		slog.Debug("ipc handshake response dropped", "media", p.media, "role", hello.Role)
		return
	}
	slog.Debug("ipc handshake ok", "media", p.media, "role", hello.Role)
	slog.Debug("ipc read loop entered", "media", p.media, "role", p.role)
	// Line 288 armed a handshake read deadline; mark deadlineSet=true so the
	// first idle Peek(1) always clears it and read-only media pipes never time out.
	deadlineSet := true
	for {
		if r.Buffered() == 0 {
			if deadlineSet {
				p.conn.SetReadDeadline(time.Time{})
				deadlineSet = false
			}
			if _, err := r.Peek(1); err != nil {
				slog.Debug("ipc peer closed", "media", p.media, "role", p.role, "error", err)
				return
			}
		}
		p.conn.SetReadDeadline(time.Now().Add(ioTimeout))
		deadlineSet = true
		kind, data, err := ReadFrame(r)
		if err != nil {
			slog.Debug("ipc peer read failed", "media", p.media, "role", p.role, "error", err)
			return
		}
		switch {
		case p.media && kind == Video && hello.Role == Host:
			if s.hasControl(Host) {
				s.handler.Frame(Host, kind, data)
			}
		case !p.media && kind == Input && hello.Role == UI:
			s.handler.Frame(UI, kind, data)
		case !p.media && kind == Control:
			var req Request
			if json.Unmarshal(data, &req) != nil || req.ID == "" {
				slog.Debug("ipc control malformed", "media", p.media, "role", p.role, "len", len(data))
				return
			}
			var res Response
			res.ID = req.ID
			if req.Method == "hello" {
				res.Error = &Fault{"NOT_SUPPORTED", "hello already completed"}
			} else {
				res.Result, res.Error = s.handler.Call(ctx, hello.Role, req)
			}
			res.OK = res.Error == nil
			b, err := json.Marshal(res)
			if err != nil || !p.send(Control, b) {
				slog.Debug("ipc control response failed", "media", p.media, "role", p.role, "method", req.Method)
				return
			}
		default:
			slog.Debug("ipc frame dropped", "media", p.media, "role", p.role, "kind", kind)
			s.Dropped.Add(1)
		}
	}
}

func (s *Server) remove(p *peer) {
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

func (s *Server) Broadcast(role string, kind byte, data []byte) {
	var videoDropped bool
	s.mu.Lock()
	if kind == Video && !s.hasControlLocked(role) {
		s.mu.Unlock()
		return
	}
	for p := range s.peers {
		if p.role != "" && (role == "" || p.role == role) && p.media == (kind == Video) {
			if !p.send(kind, data) {
				n := s.Dropped.Add(1)
				if kind == Video {
					videoDropped = true
					if n == 1 || n%10 == 0 {
						slog.Warn("ipc video frame dropped (receiver queue full)", "role", p.role, "queue_cap", cap(p.queue), "total_dropped", n)
					}
				} else if n == 1 || n%20 == 0 {
					slog.Warn("ipc frame dropped (control/input queue full)", "role", p.role, "kind", kind, "queue_cap", cap(p.queue), "total_dropped", n)
				}
			}
		}
	}
	s.mu.Unlock()
	if videoDropped && s.dropHandler != nil {
		s.dropHandler.VideoDropped(role, data)
	}
}

// BroadcastCoalesced delivers a latest-wins high-frequency input frame (such as mouse_move)
// to control peers matching role without ever overflowing or closing the control queue.
func (s *Server) BroadcastCoalesced(role string, kind byte, data []byte) {
	if kind != Input {
		s.Broadcast(role, kind, data)
		return
	}
	s.mu.Lock()
	for p := range s.peers {
		if p.role != "" && (role == "" || p.role == role) && !p.media {
			p.sendCoalesced(data)
		}
	}
	s.mu.Unlock()
}

func (s *Server) Event(role, event string, data any) {
	b, err := json.Marshal(struct {
		Event string `json:"event"`
		Data  any    `json:"data"`
	}{event, data})
	if err == nil {
		s.Broadcast(role, Control, b)
	}
}
