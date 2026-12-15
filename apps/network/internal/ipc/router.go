package ipc

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"time"
	"unicode/utf8"
)

const (
	maxRequestID     = 128
	maxMethod        = 80
	maxInvalidFrames = 8
	requestTimeout   = 15 * time.Second
	protocolVersion  = 1
)

type handshake struct {
	Role    string `json:"role"`
	Profile string `json:"profile"`
	Proto   int    `json:"proto"`
}

func (s *Server) read(p *peer) {
	defer s.wg.Done()
	defer s.remove(p)
	defer p.close()
	size := controlBufSz
	if p.media {
		size = mediaBufSz
	}
	r := bufio.NewReaderSize(p.conn, size)
	if err := p.conn.SetReadDeadline(time.Now().Add(s.ioTimeout)); err != nil || !s.handshake(p, r) {
		return
	}

	invalidFrames := 0
	for p.ctx.Err() == nil {
		// Idle links (including read-only media peers) must stay open. The
		// deadline is per frame, starting only once its first byte arrives.
		if err := p.conn.SetReadDeadline(time.Time{}); err != nil {
			return
		}
		if _, err := r.Peek(1); err != nil {
			return
		}
		p.touch()
		if err := p.conn.SetReadDeadline(time.Now().Add(s.ioTimeout)); err != nil {
			return
		}
		kind, size, err := readHeader(r)
		if err != nil {
			slog.Debug("ipc frame header rejected", "media", p.media, "role", p.role, "error", err)
			return
		}
		if !s.acceptsFrame(p, kind, size) {
			// Consume a well-framed but disallowed payload without allowing
			// a control peer to allocate arbitrary video-sized buffers.
			if _, err := io.CopyN(io.Discard, r, int64(size)); err != nil {
				return
			}
			s.Dropped.Add(1)
			invalidFrames++
			if invalidFrames >= maxInvalidFrames {
				return
			}
			continue
		}
		data := make([]byte, size)
		if _, err := io.ReadFull(r, data); err != nil {
			slog.Debug("ipc frame body failed", "media", p.media, "role", p.role, "error", err)
			return
		}
		if kind == Control {
			req, f := parseRequest(data)
			if f != nil {
				s.Dropped.Add(1)
				invalidFrames++
				if req.ID != "" && !s.sendResponse(p, req.ID, nil, f) {
					return
				}
				if invalidFrames >= maxInvalidFrames {
					return
				}
				continue
			}
			if !s.routeCall(p, req) {
				return
			}
		} else {
			s.handler.Frame(p.role, kind, data)
		}
		invalidFrames = 0
	}
}

func (s *Server) acceptsFrame(p *peer, kind byte, size int) bool {
	if p.media {
		if p.role != Host || !s.hasControl(Host) {
			return false
		}
		switch kind {
		case Video:
			return size > VideoHeader
		case Audio:
			return size >= AudioFrameOverhead
		default:
			return false
		}
	}
	return kind == Control || (p.role == UI && kind == Input && size > 0)
}

func (s *Server) handshake(p *peer, r *bufio.Reader) bool {
	kind, size, err := readHeader(r)
	if err != nil || kind != Control {
		return false
	}
	data := make([]byte, size)
	if _, err := io.ReadFull(r, data); err != nil {
		return false
	}
	req, f := parseRequest(data)
	if req.ID == "" {
		return false
	}
	method := "hello"
	if p.media {
		method = "media.hello"
	}
	var h handshake
	var result any
	if f == nil {
		switch {
		case req.Method != method || json.Unmarshal(req.Params, &h) != nil || (h.Role != UI && h.Role != Host):
			f = &Fault{"AUTH_FAILED", method + " with a valid role is required"}
		case (!p.media || h.Proto != 0) && h.Proto != protocolVersion:
			f = &Fault{"PROTO_UNSUPPORTED", "expected protocol 1"}
		case (!p.media || h.Profile != "") && h.Profile != s.profile:
			f = &Fault{"AUTH_FAILED", "IPC profile mismatch"}
		case !p.media:
			ctx, cancel := context.WithTimeout(p.ctx, s.ioTimeout)
			result, f = s.handler.Call(ctx, h.Role, req)
			if ctx.Err() == context.DeadlineExceeded {
				result, f = nil, &Fault{"TIMEOUT", "IPC hello timed out"}
			}
			cancel()
		}
	}
	reply, valid := marshalResponse(req.ID, result, f)
	if f != nil || !valid {
		_ = s.writeFrame(p.conn, Control, reply)
		return false
	}
	if !p.media {
		guard := s.roleLifecycle(h.Role)
		guard.Lock()
		defer guard.Unlock()
	}
	// Only attach a peer after its hello reply is queued. Events may follow
	// immediately, but can never be delivered ahead of that acknowledgement.
	attached := func() bool {
		s.mu.Lock()
		if s.closed || p.ctx.Err() != nil {
			s.mu.Unlock()
			return false
		}
		if !p.media && s.controlPeersLocked(h.Role) >= maxControlPeersPerRole {
			old := s.oldestControlPeerLocked(h.Role)
			if old != nil && time.Since(time.Unix(0, old.lastSeen.Load())) >= minControlEvictIdle {
				// Replace a silent control peer of the same role. Its reader is
				// released by p.close and remove() drops it from the map.
				old.close()
				s.logReject(p.conn.RemoteAddr(), errors.New("replaced idle "+h.Role+" control peer"))
			} else {
				s.mu.Unlock()
				s.rejectHandshake(p, req.ID, h.Role)
				return false
			}
		}
		if !p.send(Control, reply) {
			s.mu.Unlock()
			return false
		}
		p.touch()
		p.role = h.Role
		if !p.media {
			s.adjustControlCount(p.role, 1)
		}
		s.mu.Unlock()
		return true
	}()
	if attached && !p.media {
		// Report outside s.mu: handlers may query HasRole in response.
		if ch, ok := s.handler.(ConnectHandler); ok {
			ch.Connected(h.Role)
		}
	}
	return attached
}

// rejectHandshake tells an over-quota control peer why it was refused before
// closing its pipe. The caller holds no Server.mu, so a slow reader cannot
// stall unrelated peers; the write is bounded by ioTimeout.
func (s *Server) rejectHandshake(p *peer, id, role string) {
	busy, _ := marshalResponse(id, nil, &Fault{"PEER_LIMIT", "too many active " + role + " connections"})
	_ = s.writeFrame(p.conn, Control, busy)
	s.logReject(p.conn.RemoteAddr(), errors.New("too many active "+role+" connections"))
}

func parseRequest(data []byte) (Request, *Fault) {
	var req Request
	invalid := func() *Fault { return &Fault{"INVALID_REQUEST", "invalid IPC request envelope"} }
	if !utf8.Valid(data) || !isObject(data) {
		return req, invalid()
	}
	// Recover the request ID even if method or params have the wrong type so
	// a bad call can receive a correlated error instead of killing the pipe.
	var raw struct {
		ID     json.RawMessage `json:"id"`
		Method json.RawMessage `json:"method"`
		Params json.RawMessage `json:"params"`
	}
	if json.Unmarshal(data, &raw) != nil {
		return req, invalid()
	}
	if json.Unmarshal(raw.ID, &req.ID) != nil || !isID(req.ID) {
		req.ID = ""
		return req, invalid()
	}
	if json.Unmarshal(raw.Method, &req.Method) != nil || !isMethod(req.Method) {
		return req, invalid()
	}
	// An omitted or null params is treated as an empty object for legacy
	// callers. Parameter values and ownership are checked by the handler.
	trimmed := bytes.TrimSpace(raw.Params)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		req.Params = json.RawMessage(`{}`)
	} else if !isObject(trimmed) {
		return req, invalid()
	} else {
		req.Params = raw.Params
	}
	return req, nil
}

func isObject(data []byte) bool {
	data = bytes.TrimSpace(data)
	return len(data) > 0 && data[0] == '{'
}

func isID(id string) bool {
	if len(id) == 0 || len(id) > maxRequestID {
		return false
	}
	for i := 0; i < len(id); i++ {
		if id[i] < 0x21 || id[i] > 0x7e {
			return false
		}
	}
	return true
}

func isMethod(method string) bool {
	if len(method) == 0 || len(method) > maxMethod {
		return false
	}
	for i := 0; i < len(method); i++ {
		c := method[i]
		if (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '.' && c != '_' && c != '-' {
			return false
		}
	}
	return true
}

func (s *Server) routeCall(p *peer, req Request) bool {
	if req.Method == "hello" || req.Method == "media.hello" {
		return s.sendResponse(p, req.ID, nil, &Fault{"NOT_SUPPORTED", "hello already completed"})
	}
	ctx, cancel := context.WithTimeout(p.ctx, requestTimeout)
	defer cancel()
	result, f := s.handler.Call(ctx, p.role, req)
	if p.ctx.Err() != nil {
		return false
	}
	if ctx.Err() == context.DeadlineExceeded {
		result, f = nil, &Fault{"TIMEOUT", "IPC request timed out"}
	}
	return s.sendResponse(p, req.ID, result, f)
}

func (s *Server) sendResponse(p *peer, id string, result any, f *Fault) bool {
	reply, _ := marshalResponse(id, result, f)
	return p.reply(reply, s.ioTimeout)
}

func marshalResponse(id string, result any, f *Fault) ([]byte, bool) {
	if f != nil {
		result = nil
	}
	b, err := json.Marshal(Response{ID: id, OK: f == nil, Result: result, Error: f})
	if err == nil && len(b) <= MaxControl {
		return b, true
	}
	// Invalid handler output must fail the individual call without breaking
	// the connection or writing a frame larger than the peer can accept.
	b, _ = json.Marshal(Response{ID: id, Error: &Fault{"INTERNAL_ERROR", "IPC response could not be encoded"}})
	return b, false
}
