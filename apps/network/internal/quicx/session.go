package quicx

import (
	"bufio"
	"bytes"
	"compress/flate"
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"net"
	"strconv"
	"sync"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/ipc"
)

const (
	capBinInput    = "bin_input"
	capDeflateCtrl = "deflate_ctrl"
	capAudio       = "audio"
	// capViewOnly is only ever sent in the auth request (never negotiated into
	// auth_ok): it tells the host that this controller will not open the input
	// stream, so the host must not wait for one before accepting audio.
	capViewOnly = "view_only"

	binInputMouseMove   byte = 0x01
	binInputMouseButton byte = 0x02
	binInputKey         byte = 0x03
	binInputWheel       byte = 0x04

	deflateCtrlMinBytes = 512
	maxDecompressedCtrl = 1 << 20
)

var supportedCaps = []string{capBinInput, capDeflateCtrl, capAudio}

var ErrVideoWriteTimeout = errors.New("QUIC video write timed out")

// ErrControlNotObject reports an application control payload that is not a JSON
// object. A literal "null" decodes into a nil map without any error, so writing
// into the decoded payload would panic on a hostile or buggy peer.
var ErrControlNotObject = errors.New("QUIC control payload is not a JSON object")

var flateWriterPool = sync.Pool{
	New: func() any {
		fw, _ := flate.NewWriter(io.Discard, flate.BestSpeed)
		return fw
	},
}

type Permission struct {
	View    bool `json:"view"`
	Control bool `json:"control"`
}

type controlMessage struct {
	Type       string          `json:"type"`
	SessionID  string          `json:"session_id,omitempty"`
	Password   string          `json:"password,omitempty"`
	Permission *Permission     `json:"permission,omitempty"`
	Reason     string          `json:"reason,omitempty"`
	Time       int64           `json:"t,omitempty"`
	RTTMs      float64         `json:"rtt_ms,omitempty"`
	Data       json.RawMessage `json:"data,omitempty"`
	Caps       []string        `json:"caps,omitempty"`
	Platform   string          `json:"platform,omitempty"`
	Compressed string          `json:"z,omitempty"`
}

type Session struct {
	Conn          *quic.Conn
	Permission    Permission
	log           *slog.Logger
	sessionID     string
	peerPlatform  string
	client        bool
	binInput      bool
	deflateCtrl   bool
	control       *quic.Stream
	reader        *bufio.Reader
	video         *quic.Stream
	videoWriteBuf []byte
	input         *quic.Stream
	audio         *quic.Stream
	// lastStreamID is the highest client-initiated bidirectional stream ID that
	// was opened (ui) or accepted (host). Every later media stream must have a
	// larger even ID; fixed IDs are deliberately not assumed. The file stream
	// shares this ordering and is accepted after the fixed media streams.
	lastStreamID quic.StreamID
	// File transfer state (protocol.md §2.6). fileWant marks a pending
	// file_accept on the host; fileCur is the stream being read; fileActive
	// reserves the single controller-side sender slot.
	fileMu     sync.Mutex
	fileWant   bool
	fileCur    *quic.Stream
	fileActive bool
	// inputAbsent records that the peer announced a view-only session, so no
	// input stream exists after the audio stream took the next ID.
	inputAbsent bool
	controlMu   sync.Mutex
	onClose     func()
	closeOnce   sync.Once
}

// nextClientStreamID reports whether id is a plausible successor of prev for a
// client-initiated bidirectional stream: even and strictly increasing.
func nextClientStreamID(prev, id quic.StreamID) bool {
	return id%2 == 0 && id > prev
}

func (s *Session) logger() *slog.Logger {
	if s != nil && s.log != nil {
		return s.log
	}
	return componentLogger()
}

// SetCleanup registers an optional callback invoked when the session is closed
// (e.g. to release a per-session relay quic.Transport and PacketConn).
func (s *Session) SetCleanup(fn func()) { s.onClose = fn }

func intersectCaps(offered []string) []string {
	if len(offered) == 0 {
		return nil
	}
	var out []string
	for _, sup := range supportedCaps {
		for _, c := range offered {
			if c == sup {
				out = append(out, sup)
				break
			}
		}
	}
	return out
}

func hasCap(caps []string, name string) bool {
	for _, c := range caps {
		if c == name {
			return true
		}
	}
	return false
}

func (e *expected) Accept(ctx context.Context) (handshake, error) {
	select {
	case <-ctx.Done():
		return handshake{}, ctx.Err()
	case h := <-e.result:
		return h, h.err
	}
}

func AuthorizeClient(ctx context.Context, c *quic.Conn, id, password string, viewOnly bool, logs ...*slog.Logger) (*Session, error) {
	log := componentLogger()
	if len(logs) > 0 && logs[0] != nil {
		log = logs[0].With("component", "quicx")
	}
	log = log.With("session_id", id, "role", "ui")
	start := time.Now()
	log.Info("quic authorization started", "remote", c.RemoteAddr().String(),
		"has_password", password != "", "password_len", len(password), "view_only", viewOnly,
		"quic_version", c.ConnectionState().Version.String(),
		"tls_version", tlsVersionName(c.ConnectionState().TLS.Version))
	fail := func(stage string, err error) (*Session, error) {
		log.Warn("quic authorization failed", "stage", stage, "error", err,
			"elapsed_ms", time.Since(start).Milliseconds())
		return nil, err
	}
	stream, err := c.OpenStreamSync(ctx)
	if err != nil {
		return fail("open control stream", err)
	}
	if stream.StreamID() != 0 {
		return fail("control stream id", ErrAuth)
	}
	stream.SetDeadline(time.Now().Add(streamTimeout))
	requestCaps := supportedCaps
	if viewOnly {
		// Advertised once, request-only: the host uses it to know that no input
		// stream will follow the video stream.
		requestCaps = append(append([]string(nil), supportedCaps...), capViewOnly)
	}
	if err := writeJSON(stream, controlMessage{Type: "auth", SessionID: id, Password: password, Caps: requestCaps}); err != nil {
		return fail("write auth request", err)
	}
	log.Debug("quic auth request sent", "caps", requestCaps)
	r := lineReader(stream)
	var reply controlMessage
	if err := readJSON(r, &reply); err != nil {
		return fail("read auth reply", err)
	}
	if reply.Type != "auth_ok" || reply.Permission == nil || !reply.Permission.View {
		return fail("auth reply rejected", ErrAuth)
	}
	stream.SetDeadline(time.Time{})
	s := &Session{
		Conn:         c,
		Permission:   *reply.Permission,
		log:          log,
		sessionID:    id,
		peerPlatform: reply.Platform,
		client:       true,
		binInput:     hasCap(reply.Caps, capBinInput),
		deflateCtrl:  hasCap(reply.Caps, capDeflateCtrl),
		control:      stream,
		reader:       r,
		lastStreamID: stream.StreamID(),
	}
	log.Info("quic authorization accepted", "permission_view", reply.Permission.View,
		"permission_control", reply.Permission.Control, "caps", reply.Caps,
		"peer_platform", reply.Platform, "elapsed_ms", time.Since(start).Milliseconds())
	video, err := c.OpenStreamSync(ctx)
	if err != nil {
		return fail("open video stream", err)
	}
	if !nextClientStreamID(s.lastStreamID, video.StreamID()) {
		return fail("video stream id", ErrAuth)
	}
	s.lastStreamID = video.StreamID()
	if err := video.Close(); err != nil {
		return fail("close video stream send side", err)
	}
	s.video = video
	if viewOnly {
		s.Permission.Control = false
	}
	if s.Permission.Control {
		input, err := c.OpenStreamSync(ctx)
		if err != nil {
			return fail("open input stream", err)
		}
		if !nextClientStreamID(s.lastStreamID, input.StreamID()) {
			return fail("input stream id", ErrAuth)
		}
		s.lastStreamID = input.StreamID()
		s.input = input
	}
	// Audio is a view-level stream: it follows video, and input when this
	// controller was granted control, regardless of the local view-only switch.
	if hasCap(reply.Caps, capAudio) {
		audio, err := c.OpenStreamSync(ctx)
		if err != nil {
			return fail("open audio stream", err)
		}
		if !nextClientStreamID(s.lastStreamID, audio.StreamID()) {
			return fail("audio stream id", ErrAuth)
		}
		s.lastStreamID = audio.StreamID()
		if err := audio.Close(); err != nil {
			return fail("close audio stream send side", err)
		}
		s.audio = audio
	}
	log.Info("quic session ready", "permission_view", s.Permission.View,
		"permission_control", s.Permission.Control, "caps", reply.Caps,
		"elapsed_ms", time.Since(start).Milliseconds())
	return s, nil
}

func AuthorizeHost(ctx context.Context, h handshake, allow Permission, expectedPassword, localPlatform string, logs ...*slog.Logger) (*Session, error) {
	log := componentLogger()
	if len(logs) > 0 && logs[0] != nil {
		log = logs[0].With("component", "quicx")
	}
	log = log.With("session_id", h.request.SessionID, "role", "host")
	start := time.Now()
	log.Info("quic authorization started", "remote", h.conn.RemoteAddr().String(),
		"request_caps", h.request.Caps, "has_password", h.request.Password != "",
		"password_len", len(h.request.Password), "password_required", expectedPassword != "",
		"allow_view", allow.View, "allow_control", allow.Control)
	fail := func(stage string, err error) (*Session, error) {
		log.Warn("quic authorization failed", "stage", stage, "error", err,
			"elapsed_ms", time.Since(start).Milliseconds())
		return nil, err
	}
	h.stream.SetWriteDeadline(time.Now().Add(streamTimeout))
	if !allow.View || (expectedPassword != "" && subtle.ConstantTimeCompare([]byte(h.request.Password), []byte(expectedPassword)) != 1) {
		reason := "permission rejected"
		if allow.View && expectedPassword != "" {
			reason = "password mismatch"
		}
		log.Warn("quic authorization rejected", "reason", reason)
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
		} else {
			log.Debug("quic auth rejection write failed", "error", err)
		}
		return nil, ErrAuth
	}
	negotiated := intersectCaps(h.request.Caps)
	if err := writeJSON(h.stream, controlMessage{Type: "auth_ok", Permission: &allow, Caps: negotiated, Platform: localPlatform}); err != nil {
		return fail("write auth reply", err)
	}
	h.stream.SetWriteDeadline(time.Time{})
	log.Info("quic authorization accepted", "permission_view", allow.View,
		"permission_control", allow.Control, "caps", negotiated, "local_platform", localPlatform)
	video, err := h.conn.AcceptStream(ctx)
	if err != nil {
		return fail("accept video stream", err)
	}
	if !nextClientStreamID(h.stream.StreamID(), video.StreamID()) {
		return fail("video stream id", ErrAuth)
	}
	// Stream 4 opens with an empty client FIN. Its reverse direction carries video.
	video.SetReadDeadline(time.Now().Add(streamTimeout))
	var unexpected [1]byte
	if n, err := video.Read(unexpected[:]); n != 0 || err != io.EOF {
		return fail("video stream FIN", ErrAuth)
	}
	s := &Session{
		Conn:         h.conn,
		Permission:   allow,
		log:          log,
		sessionID:    h.request.SessionID,
		binInput:     hasCap(negotiated, capBinInput),
		deflateCtrl:  hasCap(negotiated, capDeflateCtrl),
		control:      h.stream,
		reader:       h.reader,
		video:        video,
		lastStreamID: video.StreamID(),
	}
	// The audio stream is opened last: after video, and after input when the
	// controller sends input. A view-only controller skips input entirely, so
	// audio takes the next stream ID; it announces that in the auth request.
	if hasCap(negotiated, capAudio) {
		expectInput := allow.Control && !hasCap(h.request.Caps, capViewOnly)
		if expectInput {
			input, err := h.conn.AcceptStream(ctx)
			if err != nil {
				return fail("accept input stream", err)
			}
			if !nextClientStreamID(s.lastStreamID, input.StreamID()) {
				return fail("input stream id", ErrAuth)
			}
			s.lastStreamID = input.StreamID()
			s.input = input
		} else {
			s.inputAbsent = true
		}
		audio, err := h.conn.AcceptStream(ctx)
		if err != nil {
			return fail("accept audio stream", err)
		}
		if !nextClientStreamID(s.lastStreamID, audio.StreamID()) {
			return fail("audio stream id", ErrAuth)
		}
		s.lastStreamID = audio.StreamID()
		// Audio, like video, opens with an empty client FIN; only the reverse
		// direction carries frames.
		audio.SetReadDeadline(time.Now().Add(streamTimeout))
		if n, err := audio.Read(unexpected[:]); n != 0 || err != io.EOF {
			return fail("audio stream FIN", ErrAuth)
		}
		s.audio = audio
	}
	log.Info("quic session ready", "permission_view", s.Permission.View,
		"permission_control", s.Permission.Control, "caps", negotiated,
		"audio", s.AudioAvailable(), "input_expected", s.InputExpected(),
		"elapsed_ms", time.Since(start).Milliseconds())
	return s, nil
}

// AudioAvailable reports whether this session negotiated and established the
// QUIC audio stream (protocol.md §2.4).
func (s *Session) AudioAvailable() bool { return s != nil && s.audio != nil }

// PeerPlatform reports the friendly platform name the host announced in
// auth_ok. It is empty for older hosts that predate the field.
func (s *Session) PeerPlatform() string {
	if s == nil {
		return ""
	}
	return s.peerPlatform
}

// InputExpected reports whether an input stream is (or may still be) present.
// It is false only when the peer announced a view-only session before audio
// took the next stream ID.
func (s *Session) InputExpected() bool { return s != nil && !s.inputAbsent }

func (s *Session) Close() {
	s.closeOnce.Do(func() {
		s.logger().Info("quic session closing", "session_id", s.sessionID, "reason", "session closed",
			"role", s.roleName(), "remote", s.Conn.RemoteAddr().String())
		s.Conn.CloseWithError(0, "session closed")
		if s.onClose != nil {
			s.onClose()
		}
	})
}

func (s *Session) CloseFailure(reason string) {
	s.closeOnce.Do(func() {
		s.logger().Info("quic session closing", "session_id", s.sessionID, "reason", reason,
			"role", s.roleName(), "remote", s.Conn.RemoteAddr().String())
		s.Conn.CloseWithError(1, reason)
		if s.onClose != nil {
			s.onClose()
		}
	})
}

func (s *Session) roleName() string {
	if s.client {
		return "ui"
	}
	return "host"
}

func (s *Session) WriteVideo(data []byte) error {
	if s.client || len(data) < ipc.VideoHeader || len(data) >= ipc.MaxFrame {
		return ipc.ErrFrameSize
	}
	s.video.SetWriteDeadline(time.Now().Add(streamTimeout))
	need := 4 + len(data)
	if cap(s.videoWriteBuf) < need || (cap(s.videoWriteBuf) > 2<<20 && need < 256<<10) {
		s.videoWriteBuf = make([]byte, need)
	} else {
		s.videoWriteBuf = s.videoWriteBuf[:need]
	}
	binary.LittleEndian.PutUint32(s.videoWriteBuf[:4], uint32(len(data)))
	copy(s.videoWriteBuf[4:], data)
	if err := ipc.WriteAll(s.video, s.videoWriteBuf); err != nil {
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return fmt.Errorf("%w: %v", ErrVideoWriteTimeout, err)
		}
		return err
	}
	return nil
}

func (s *Session) ReadVideo(deliver func([]byte)) error {
	r := bufio.NewReaderSize(s.video, 64*1024)
	var header [4]byte
	for {
		if _, err := io.ReadFull(r, header[:]); err != nil {
			return err
		}
		n := binary.LittleEndian.Uint32(header[:])
		if n < ipc.VideoHeader || n >= ipc.MaxFrame {
			return ipc.ErrFrameSize
		}
		data := make([]byte, n)
		if _, err := io.ReadFull(r, data); err != nil {
			return err
		}
		deliver(data)
	}
}

type inputMessage struct {
	Event json.RawMessage `json:"event"`
}

type InputEvent struct {
	Kind   string   `json:"kind"`
	Code   *uint16  `json:"code,omitempty"`
	Button *uint8   `json:"button,omitempty"`
	Down   *bool    `json:"down,omitempty"`
	X      *float64 `json:"x,omitempty"`
	Y      *float64 `json:"y,omitempty"`
	Screen *uint8   `json:"screen,omitempty"`
	DX     *float64 `json:"dx,omitempty"`
	DY     *float64 `json:"dy,omitempty"`
	Text   *string  `json:"text,omitempty"`
}

func encodeBinaryInput(event json.RawMessage, buf *[6]byte) ([]byte, bool) {
	var in InputEvent
	if json.Unmarshal(event, &in) != nil {
		return nil, false
	}
	return encodeBinaryInputStruct(&in, buf)
}

func encodeBinaryInputStruct(in *InputEvent, buf *[6]byte) ([]byte, bool) {
	switch in.Kind {
	case "mouse_move":
		if in.Screen == nil || in.X == nil || in.Y == nil {
			return nil, false
		}
		x, y := *in.X, *in.Y
		if x < 0 || x > 1 || y < 0 || y > 1 || math.IsNaN(x) || math.IsNaN(y) {
			return nil, false
		}
		buf[0] = binInputMouseMove
		buf[1] = *in.Screen
		binary.LittleEndian.PutUint16(buf[2:4], uint16(math.Round(x*65535.0)))
		binary.LittleEndian.PutUint16(buf[4:6], uint16(math.Round(y*65535.0)))
		return buf[:6], true
	case "mouse_button":
		if in.Button == nil || *in.Button == 0 || in.Down == nil {
			return nil, false
		}
		buf[0] = binInputMouseButton
		buf[1] = *in.Button
		if *in.Down {
			buf[2] = 1
		} else {
			buf[2] = 0
		}
		return buf[:3], true
	case "key":
		if in.Code == nil || in.Down == nil {
			return nil, false
		}
		buf[0] = binInputKey
		binary.LittleEndian.PutUint16(buf[1:3], *in.Code)
		if *in.Down {
			buf[3] = 1
		} else {
			buf[3] = 0
		}
		return buf[:4], true
	case "wheel":
		if in.DX == nil || in.DY == nil {
			return nil, false
		}
		dx, dy := *in.DX, *in.DY
		if math.IsNaN(dx) || math.IsInf(dx, 0) || math.IsNaN(dy) || math.IsInf(dy, 0) ||
			math.Trunc(dx) != dx || math.Trunc(dy) != dy ||
			dx < -32768 || dx > 32767 || dy < -32768 || dy > 32767 {
			return nil, false
		}
		buf[0] = binInputWheel
		binary.LittleEndian.PutUint16(buf[1:3], uint16(int16(dx)))
		binary.LittleEndian.PutUint16(buf[3:5], uint16(int16(dy)))
		return buf[:5], true
	default:
		return nil, false
	}
}

func readBinaryInput(r *bufio.Reader, tag byte) (json.RawMessage, error) {
	switch tag {
	case binInputMouseMove:
		var buf [6]byte
		if _, err := io.ReadFull(r, buf[:]); err != nil {
			return nil, err
		}
		x := float64(binary.LittleEndian.Uint16(buf[2:4])) / 65535.0
		y := float64(binary.LittleEndian.Uint16(buf[4:6])) / 65535.0
		out := make([]byte, 0, 64)
		out = append(out, `{"kind":"mouse_move","screen":`...)
		out = strconv.AppendUint(out, uint64(buf[1]), 10)
		out = append(out, `,"x":`...)
		out = strconv.AppendFloat(out, x, 'f', 6, 64)
		out = append(out, `,"y":`...)
		out = strconv.AppendFloat(out, y, 'f', 6, 64)
		out = append(out, '}')
		return out, nil
	case binInputMouseButton:
		var buf [3]byte
		if _, err := io.ReadFull(r, buf[:]); err != nil {
			return nil, err
		}
		out := make([]byte, 0, 48)
		out = append(out, `{"kind":"mouse_button","button":`...)
		out = strconv.AppendUint(out, uint64(buf[1]), 10)
		out = append(out, `,"down":`...)
		out = strconv.AppendBool(out, buf[2] != 0)
		out = append(out, '}')
		return out, nil
	case binInputKey:
		var buf [4]byte
		if _, err := io.ReadFull(r, buf[:]); err != nil {
			return nil, err
		}
		code := binary.LittleEndian.Uint16(buf[1:3])
		out := make([]byte, 0, 40)
		out = append(out, `{"kind":"key","code":`...)
		out = strconv.AppendUint(out, uint64(code), 10)
		out = append(out, `,"down":`...)
		out = strconv.AppendBool(out, buf[3] != 0)
		out = append(out, '}')
		return out, nil
	case binInputWheel:
		var buf [5]byte
		if _, err := io.ReadFull(r, buf[:]); err != nil {
			return nil, err
		}
		dx := int16(binary.LittleEndian.Uint16(buf[1:3]))
		dy := int16(binary.LittleEndian.Uint16(buf[3:5]))
		out := make([]byte, 0, 44)
		out = append(out, `{"kind":"wheel","dx":`...)
		out = strconv.AppendInt(out, int64(dx), 10)
		out = append(out, `,"dy":`...)
		out = strconv.AppendInt(out, int64(dy), 10)
		out = append(out, '}')
		return out, nil
	default:
		return nil, fmt.Errorf("unknown binary input tag 0x%02x", tag)
	}
}

func (s *Session) WriteInput(event json.RawMessage) error {
	if !s.client || !s.Permission.Control || s.input == nil {
		return ErrAuth
	}
	s.input.SetWriteDeadline(time.Now().Add(streamTimeout))
	if s.binInput {
		var buf [6]byte
		if frame, ok := encodeBinaryInput(event, &buf); ok {
			return ipc.WriteAll(s.input, frame)
		}
	}
	return writeJSON(s.input, inputMessage{event})
}

// WriteInputEvent avoids redundant JSON unmarshaling when the caller has already
// parsed and validated the InputEvent struct.
func (s *Session) WriteInputEvent(in *InputEvent, raw json.RawMessage) error {
	if !s.client || !s.Permission.Control || s.input == nil {
		return ErrAuth
	}
	s.input.SetWriteDeadline(time.Now().Add(streamTimeout))
	if s.binInput && in != nil {
		var buf [6]byte
		if frame, ok := encodeBinaryInputStruct(in, &buf); ok {
			return ipc.WriteAll(s.input, frame)
		}
	}
	if len(raw) == 0 && in != nil {
		var err error
		raw, err = json.Marshal(in)
		if err != nil {
			return err
		}
	}
	return writeJSON(s.input, inputMessage{raw})
}

func (s *Session) ReadInput(ctx context.Context, deliver func(json.RawMessage)) error {
	stream := s.input
	if stream == nil {
		// Legacy path (peer did not negotiate audio): the input stream is
		// accepted lazily on its first frame.
		if s.inputAbsent || !s.Permission.Control {
			return ErrAuth
		}
		st, err := s.Conn.AcceptStream(ctx)
		if err != nil {
			return err
		}
		if !nextClientStreamID(s.lastStreamID, st.StreamID()) {
			return ErrAuth
		}
		s.lastStreamID = st.StreamID()
		s.input = st
		stream = st
	}
	r := lineReader(stream)
	for {
		b, err := r.Peek(1)
		if err != nil {
			return err
		}
		if s.binInput && b[0] >= binInputMouseMove && b[0] <= binInputWheel {
			raw, err := readBinaryInput(r, b[0])
			if err != nil {
				return err
			}
			deliver(raw)
			continue
		}
		var in inputMessage
		if err := readJSON(r, &in); err != nil {
			return err
		}
		deliver(in.Event)
	}
}

func compressControl(data []byte) (string, bool) {
	if len(data) < deflateCtrlMinBytes {
		return "", false
	}
	var buf bytes.Buffer
	fw := flateWriterPool.Get().(*flate.Writer)
	fw.Reset(&buf)
	if _, err := fw.Write(data); err != nil {
		_ = fw.Close()
		fw.Reset(io.Discard)
		flateWriterPool.Put(fw)
		return "", false
	}
	if err := fw.Close(); err != nil {
		fw.Reset(io.Discard)
		flateWriterPool.Put(fw)
		return "", false
	}
	fw.Reset(io.Discard)
	flateWriterPool.Put(fw)
	b64 := base64.StdEncoding.EncodeToString(buf.Bytes())
	if len(b64) >= len(data) {
		return "", false
	}
	return b64, true
}

func decompressControl(b64 string) (json.RawMessage, error) {
	compressed, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return nil, err
	}
	fr := flate.NewReader(bytes.NewReader(compressed))
	defer fr.Close()
	raw, err := io.ReadAll(io.LimitReader(fr, maxDecompressedCtrl+1))
	if err != nil {
		return nil, err
	}
	if len(raw) == 0 || len(raw) > maxDecompressedCtrl {
		return nil, ipc.ErrFrameSize
	}
	return json.RawMessage(raw), nil
}

func (s *Session) writeControl(m controlMessage) error {
	s.controlMu.Lock()
	defer s.controlMu.Unlock()
	s.control.SetWriteDeadline(time.Now().Add(streamTimeout))
	return writeJSON(s.control, m)
}

// SendControl sends an application control payload (quality, monitor switch,
// lock screen, clipboard, etc.) over stream 0 to the remote peer.
func (s *Session) SendControl(data json.RawMessage) error {
	if s.deflateCtrl {
		if b64, ok := compressControl(data); ok {
			return s.writeControl(controlMessage{Type: "control_z", Compressed: b64})
		}
	}
	return s.writeControl(controlMessage{Type: "control", Data: data})
}

// ParseControlObject decodes an application control payload and guarantees the
// result is a valid JSON object: a non-nil map, never an array, scalar or null.
// It never advances session state, so a malformed body is reported as an error
// and can neither panic a caller nor mutate the session.
func ParseControlObject(raw json.RawMessage) (map[string]any, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, fmt.Errorf("%w: empty payload", ErrControlNotObject)
	}
	if trimmed[0] != '{' || trimmed[len(trimmed)-1] != '}' {
		return nil, fmt.Errorf("%w: %s", ErrControlNotObject, controlBodyPreview(trimmed))
	}
	payload := make(map[string]any, 8)
	if err := json.Unmarshal(trimmed, &payload); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrControlNotObject, err)
	}
	if payload == nil {
		return nil, fmt.Errorf("%w: null", ErrControlNotObject)
	}
	return payload, nil
}

// controlBodyPreview renders a short, log-safe prefix of a rejected control body.
func controlBodyPreview(b []byte) string {
	const maxPreview = 32
	if len(b) > maxPreview {
		return fmt.Sprintf("%q...", b[:maxPreview])
	}
	return fmt.Sprintf("%q", b)
}

// ServeControl responds to application heartbeats and forwards control messages
// on stream 0. On the client side it also sends periodic pings every second so
// live RTT measurements stay fresh throughout the session (including when RTT > 1s),
// and piggybacks the measured RTT to the host so the host can drive ABR.
func (s *Session) ServeControl(onPong func(time.Duration), onControl func(json.RawMessage)) error {
	var (
		pingMu     sync.Mutex
		sentPings  = make(map[int64]time.Time, 8)
		lastSentMs int64
		lastRTTMs  float64
		stop       = make(chan struct{})
	)
	defer close(stop)
	sendPing := func() error {
		now := time.Now()
		ms := now.UnixMilli()
		pingMu.Lock()
		if ms <= lastSentMs {
			ms = lastSentMs + 1
		}
		lastSentMs = ms
		// Prune stale unacked pings (>15s) to keep map bounded.
		for k, t := range sentPings {
			if now.Sub(t) > 15*time.Second {
				delete(sentPings, k)
			}
		}
		sentPings[ms] = now
		rtt := lastRTTMs
		pingMu.Unlock()
		return s.writeControl(controlMessage{Type: "ping", Time: ms, RTTMs: rtt})
	}
	if s.client {
		if err := sendPing(); err != nil {
			return err
		}
		go func() {
			ticker := time.NewTicker(1 * time.Second)
			defer ticker.Stop()
			for {
				select {
				case <-stop:
					return
				case <-s.Conn.Context().Done():
					return
				case <-ticker.C:
					if err := sendPing(); err != nil {
						return
					}
				}
			}
		}()
	}
	for {
		var msg controlMessage
		if err := readJSON(s.reader, &msg); err != nil {
			return err
		}
		switch msg.Type {
		case "ping":
			if !s.client && msg.RTTMs > 0 && onPong != nil {
				onPong(time.Duration(msg.RTTMs * float64(time.Millisecond)))
			}
			if err := s.writeControl(controlMessage{Type: "pong", Time: msg.Time}); err != nil {
				return err
			}
		case "pong":
			pingMu.Lock()
			sentAt, ok := sentPings[msg.Time]
			if ok {
				delete(sentPings, msg.Time)
				d := time.Since(sentAt)
				lastRTTMs = float64(d.Microseconds()) / 1000.0
				pingMu.Unlock()
				if onPong != nil {
					onPong(d)
				}
			} else {
				pingMu.Unlock()
			}
		case "control", "control_z":
			if onControl == nil {
				continue
			}
			// Control bodies come from the untrusted peer: reject anything that is
			// not a JSON object with a visible warning instead of silently treating
			// it as a delivery or tearing the session down.
			raw := json.RawMessage(nil)
			if msg.Type == "control" {
				if len(msg.Data) == 0 {
					continue
				}
				raw = msg.Data
			} else {
				if msg.Compressed == "" {
					continue
				}
				decoded, err := decompressControl(msg.Compressed)
				if err != nil {
					s.logger().Warn("rejected compressed control payload",
						"error", err, "bytes", len(msg.Compressed))
					continue
				}
				raw = decoded
			}
			if _, err := ParseControlObject(raw); err != nil {
				s.logger().Warn("rejected control payload",
					"error", err, "bytes", len(raw), "compressed", msg.Type == "control_z")
				continue
			}
			onControl(raw)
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
