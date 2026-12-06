package quicx

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/ipc"
)

type Permission struct {
	View    bool `json:"view"`
	Control bool `json:"control"`
}

type controlMessage struct {
	Type       string      `json:"type"`
	SessionID  string      `json:"session_id,omitempty"`
	Password   string      `json:"password,omitempty"`
	Permission *Permission `json:"permission,omitempty"`
	Reason     string      `json:"reason,omitempty"`
	Time       int64       `json:"t,omitempty"`
}

type Session struct {
	Conn       *quic.Conn
	Permission Permission
	client     bool
	control    *quic.Stream
	reader     *bufio.Reader
	video      *quic.Stream
	input      *quic.Stream
	controlMu  sync.Mutex
}

func (e *expected) Accept(ctx context.Context) (handshake, error) {
	select {
	case <-ctx.Done():
		return handshake{}, ctx.Err()
	case h := <-e.result:
		return h, h.err
	}
}

func AuthorizeClient(ctx context.Context, c *quic.Conn, id, password string, viewOnly bool) (*Session, error) {
	stream, err := c.OpenStreamSync(ctx)
	if err != nil {
		return nil, err
	}
	if stream.StreamID() != 0 {
		return nil, ErrAuth
	}
	stream.SetDeadline(time.Now().Add(streamTimeout))
	if err := writeJSON(stream, controlMessage{Type: "auth", SessionID: id, Password: password}); err != nil {
		return nil, err
	}
	r := lineReader(stream)
	var reply controlMessage
	if err := readJSON(r, &reply); err != nil {
		return nil, err
	}
	if reply.Type != "auth_ok" || reply.Permission == nil || !reply.Permission.View {
		return nil, ErrAuth
	}
	stream.SetDeadline(time.Time{})
	s := &Session{Conn: c, Permission: *reply.Permission, client: true, control: stream, reader: r}
	video, err := c.OpenStreamSync(ctx)
	if err != nil {
		return nil, err
	}
	if video.StreamID() != 4 {
		return nil, ErrAuth
	}
	if err := video.Close(); err != nil {
		return nil, err
	}
	s.video = video
	if viewOnly {
		s.Permission.Control = false
	}
	if s.Permission.Control {
		input, err := c.OpenStreamSync(ctx)
		if err != nil {
			return nil, err
		}
		if input.StreamID() != 8 {
			return nil, ErrAuth
		}
		s.input = input
	}
	return s, nil
}

func AuthorizeHost(ctx context.Context, h handshake, allow Permission, expectedPassword string) (*Session, error) {
	h.stream.SetWriteDeadline(time.Now().Add(streamTimeout))
	if !allow.View || (expectedPassword != "" && subtle.ConstantTimeCompare([]byte(h.request.Password), []byte(expectedPassword)) != 1) {
		if err := writeJSON(h.stream, controlMessage{Type: "auth_fail", Reason: "permission or password rejected"}); err == nil {
			// Give the reliable stream a chance to deliver the rejection before the application closes QUIC.
			h.stream.Close()
			timer := time.NewTimer(500 * time.Millisecond)
			defer timer.Stop()
			select {
			case <-ctx.Done():
			case <-h.conn.Context().Done():
			case <-timer.C:
			}
		}
		return nil, ErrAuth
	}
	if err := writeJSON(h.stream, controlMessage{Type: "auth_ok", Permission: &allow}); err != nil {
		return nil, err
	}
	h.stream.SetWriteDeadline(time.Time{})
	video, err := h.conn.AcceptStream(ctx)
	if err != nil {
		return nil, err
	}
	if video.StreamID() != 4 {
		return nil, ErrAuth
	}
	// Stream 4 opens with an empty client FIN. Its reverse direction carries video.
	video.SetReadDeadline(time.Now().Add(streamTimeout))
	var unexpected [1]byte
	if n, err := video.Read(unexpected[:]); n != 0 || err != io.EOF {
		return nil, ErrAuth
	}
	return &Session{Conn: h.conn, Permission: allow, control: h.stream, reader: h.reader, video: video}, nil
}

func (s *Session) Close() { s.Conn.CloseWithError(0, "session closed") }

func (s *Session) CloseFailure(reason string) { s.Conn.CloseWithError(1, reason) }

func (s *Session) WriteVideo(data []byte) error {
	if s.client || len(data) < ipc.VideoHeader || len(data) >= ipc.MaxFrame {
		return ipc.ErrFrameSize
	}
	s.video.SetWriteDeadline(time.Now().Add(streamTimeout))
	var n [4]byte
	binary.LittleEndian.PutUint32(n[:], uint32(len(data)))
	if err := ipc.WriteAll(s.video, n[:]); err != nil {
		return err
	}
	return ipc.WriteAll(s.video, data)
}

func (s *Session) ReadVideo(deliver func([]byte)) error {
	var header [4]byte
	for {
		if _, err := io.ReadFull(s.video, header[:]); err != nil {
			return err
		}
		n := binary.LittleEndian.Uint32(header[:])
		if n < ipc.VideoHeader || n >= ipc.MaxFrame {
			return ipc.ErrFrameSize
		}
		data := make([]byte, n)
		if _, err := io.ReadFull(s.video, data); err != nil {
			return err
		}
		deliver(data)
	}
}

type inputMessage struct {
	Event json.RawMessage `json:"event"`
}

func (s *Session) WriteInput(event json.RawMessage) error {
	if !s.client || !s.Permission.Control || s.input == nil {
		return ErrAuth
	}
	s.input.SetWriteDeadline(time.Now().Add(streamTimeout))
	return writeJSON(s.input, inputMessage{event})
}

func (s *Session) ReadInput(ctx context.Context, deliver func(json.RawMessage)) error {
	stream, err := s.Conn.AcceptStream(ctx)
	if err != nil {
		return err
	}
	if !s.Permission.Control || stream.StreamID() != 8 {
		return ErrAuth
	}
	r := lineReader(stream)
	for {
		var in inputMessage
		if err := readJSON(r, &in); err != nil {
			return err
		}
		deliver(in.Event)
	}
}

func (s *Session) writeControl(m controlMessage) error {
	s.controlMu.Lock()
	defer s.controlMu.Unlock()
	s.control.SetWriteDeadline(time.Now().Add(streamTimeout))
	return writeJSON(s.control, m)
}

// ServeControl responds to application heartbeats on stream 0. An immediate
// client heartbeat also exercises the already-authorized bidirectional stream.
func (s *Session) ServeControl(onPong func(time.Duration)) error {
	var sent time.Time
	if s.client {
		sent = time.Now()
		if err := s.writeControl(controlMessage{Type: "ping", Time: sent.UnixMilli()}); err != nil {
			return err
		}
	}
	for {
		var msg controlMessage
		if err := readJSON(s.reader, &msg); err != nil {
			return err
		}
		switch msg.Type {
		case "ping":
			if err := s.writeControl(controlMessage{Type: "pong", Time: msg.Time}); err != nil {
				return err
			}
		case "pong":
			if !sent.IsZero() && msg.Time == sent.UnixMilli() {
				onPong(time.Since(sent))
				sent = time.Time{}
			}
		}
	}
}

func lineReader(r io.Reader) *bufio.Reader { return bufio.NewReaderSize(r, ipc.MaxControl+1) }

func readJSON(r *bufio.Reader, value any) error {
	line, err := r.ReadSlice('\n')
	if errors.Is(err, bufio.ErrBufferFull) {
		return ipc.ErrFrameSize
	}
	if err != nil {
		return err
	}
	if len(line) < 3 || line[0] != '{' {
		return fmt.Errorf("expected a QUIC JSON object")
	}
	return json.Unmarshal(line, value)
}

func writeJSON(w io.Writer, value any) error {
	b, err := json.Marshal(value)
	if err != nil {
		return err
	}
	if len(b) > ipc.MaxControl {
		return ipc.ErrFrameSize
	}
	return ipc.WriteAll(w, append(b, '\n'))
}
