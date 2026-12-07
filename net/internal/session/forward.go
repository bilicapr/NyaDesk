package session

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"math"
	"sync/atomic"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
)

type inputFrame struct {
	SessionID string          `json:"session_id"`
	Event     json.RawMessage `json:"event"`
}

type inputEvent struct {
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

type button struct {
	kind string
	code uint16
}

func parseInput(raw []byte) (inputEvent, bool) {
	var in inputEvent
	if err := json.Unmarshal(raw, &in); err != nil {
		return in, false
	}
	switch in.Kind {
	case "key":
		return in, in.Code != nil && in.Down != nil
	case "mouse_button":
		return in, in.Button != nil && *in.Button != 0 && in.Down != nil
	case "mouse_move":
		return in, in.Screen != nil && normalized(in.X) && normalized(in.Y)
	case "wheel":
		return in, in.DX != nil && in.DY != nil && !math.IsInf(*in.DX, 0) && !math.IsInf(*in.DY, 0)
	case "key_text":
		return in, in.Text != nil
	default:
		return in, false
	}
}

func normalized(v *float64) bool { return v != nil && *v >= 0 && *v <= 1 }

func (m *Manager) Frame(role string, kind byte, data []byte) {
	switch {
	case role == ipc.Host && kind == ipc.Video && len(data) >= ipc.VideoHeader:
		n := binary.LittleEndian.Uint64(data)
		var (
			ch  chan []byte
			ctx context.Context
		)
		m.mu.Lock()
		for _, e := range m.sessions {
			if e.number == n && e.role == role && e.state == Connected {
				ch = e.video
				ctx = e.ctx
				break
			}
		}
		m.mu.Unlock()
		if ch != nil {
			// Apply true backpressure to the host IPC pipe instead of silently
			// dropping P-frames mid-GOP and corrupting the H.264/HEVC stream.
			select {
			case ch <- data:
			case <-ctx.Done():
			}
		}
		return
	case role == ipc.UI && kind == ipc.Input:
		var frame inputFrame
		if json.Unmarshal(data, &frame) != nil {
			return
		}
		if _, ok := parseInput(frame.Event); !ok {
			return
		}
		m.mu.Lock()
		defer m.mu.Unlock()
		e := m.sessions[frame.SessionID]
		if e == nil || e.role != role || e.state != Connected {
			return
		}
		if !e.link.Permission.Control || e.viewOnly {
			return
		}
		select {
		case e.input <- frame.Event:
		default:
			// Do not silently drop key-up or button-up events.
			m.finishLocked(e, fault("PERMISSION_DENIED", errors.New("input queue stalled")))
		}
	}
}

func (m *Manager) connected(e *entry, link *quicx.Session) {
	m.mu.Lock()
	if !m.move(e, Connected, nil) {
		m.mu.Unlock()
		return
	}
	e.link = link
	m.sink.Event(e.role, "session.permission", struct {
		SessionID string `json:"session_id"`
		quicx.Permission
	}{e.id, quicx.Permission{View: link.Permission.View, Control: link.Permission.Control && !e.viewOnly}})
	m.mu.Unlock()

	failures := make(chan error, 3)
	m.workersForLink(e, link, failures)
	select {
	case <-e.ctx.Done():
	case <-link.Conn.Context().Done():
		m.linkEnded(e, contextError(link))
	case err := <-failures:
		cause := contextError(link)
		if cause != nil {
			err = cause
		}
		m.linkEnded(e, err)
	}
}

func contextError(link *quicx.Session) error { return context.Cause(link.Conn.Context()) }

func (m *Manager) linkEnded(e *entry, err error) {
	var app *quic.ApplicationError
	if err == nil || (errors.As(err, &app) && app.ErrorCode == 0) {
		m.finish(e, nil)
		return
	}
	m.finish(e, fault("SIGNAL_REJECTED", err))
}

func (m *Manager) workersForLink(e *entry, link *quicx.Session, failures chan<- error) {
	var (
		vidFrames   atomic.Uint64
		vidBytes    atomic.Uint64
		writeUsSum  atomic.Uint64
		writeUsMax  atomic.Uint64
	)
	m.workers.Go(func() {
		ticker := time.NewTicker(1 * time.Second)
		defer ticker.Stop()
		idleLogged := false
		for {
			select {
			case <-e.ctx.Done():
				return
			case <-link.Conn.Context().Done():
				return
			case <-ticker.C:
				frames := vidFrames.Swap(0)
				bytes := vidBytes.Swap(0)
				wSum := writeUsSum.Swap(0)
				wMax := writeUsMax.Swap(0)
				if frames == 0 {
					if idleLogged {
						continue
					}
					idleLogged = true
				} else {
					idleLogged = false
				}
				avgMs := 0.0
				if frames > 0 {
					avgMs = float64(wSum) / float64(frames) / 1000.0
				}
				m.log.Info("[NET-PERF]",
					"session_id", e.id,
					"role", e.role,
					"addr", e.addr,
					"vid_fps", frames,
					"vid_kbps", int64(float64(bytes)*8.0/1000.0),
					"q_len", len(e.video),
					"quic_wr_avg_ms", math.Round(avgMs*10)/10,
					"quic_wr_max_ms", math.Round(float64(wMax)/100.0)/10,
				)
			}
		}
	})
	m.workers.Go(func() {
		failures <- link.ServeControl(func(d time.Duration) {
			m.sink.Event(e.role, "session.stats", struct {
				SessionID string  `json:"session_id"`
				RTTMs     float64 `json:"rtt_ms"`
				Addr      string  `json:"addr,omitempty"`
			}{e.id, float64(d.Microseconds()) / 1000.0, e.addr})
		}, func(raw json.RawMessage) {
			var payload map[string]any
			if err := json.Unmarshal(raw, &payload); err != nil {
				return
			}
			payload["session_id"] = e.id
			m.sink.Event(e.role, "session.control", payload)
		})
	})
	if e.role == ipc.UI {
		m.workers.Go(func() {
			failures <- link.ReadVideo(func(data []byte) {
				vidFrames.Add(1)
				vidBytes.Add(uint64(len(data)))
				m.deliverVideo(e, data)
			})
		})
		if link.Permission.Control && !e.viewOnly {
			m.workers.Go(func() { failures <- writeQueued(e, e.input, func(data []byte) error { return link.WriteInput(data) }) })
		}
	} else {
		m.workers.Go(func() {
			failures <- writeQueued(e, e.video, func(data []byte) error {
				t0 := time.Now()
				err := link.WriteVideo(data)
				if err == nil {
					us := uint64(time.Since(t0).Microseconds())
					vidFrames.Add(1)
					vidBytes.Add(uint64(len(data)))
					writeUsSum.Add(us)
					for {
						cur := writeUsMax.Load()
						if us <= cur || writeUsMax.CompareAndSwap(cur, us) {
							break
						}
					}
				}
				return err
			})
		})
		if link.Permission.Control {
			m.workers.Go(func() { failures <- link.ReadInput(e.ctx, func(data json.RawMessage) { m.deliverInput(e, data) }) })
		}
	}
}

func (m *Manager) SendControl(role, id string, data json.RawMessage) error {
	m.mu.Lock()
	e := m.sessions[id]
	var link *quicx.Session
	if e != nil && e.role == role && e.state == Connected {
		link = e.link
	}
	m.mu.Unlock()
	if link == nil {
		return errors.New("session not connected")
	}
	return link.SendControl(data)
}

func writeQueued(e *entry, queue <-chan []byte, write func([]byte) error) error {
	for {
		select {
		case <-e.ctx.Done():
			return e.ctx.Err()
		case data := <-queue:
			if err := write(data); err != nil {
				return err
			}
		}
	}
}

func (m *Manager) deliverVideo(e *entry, data []byte) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if e.state == Connected && binary.LittleEndian.Uint64(data) == e.number {
		m.sink.Broadcast(ipc.UI, ipc.Video, data)
	}
}

func (m *Manager) deliverInput(e *entry, data json.RawMessage) {
	in, ok := parseInput(data)
	if !ok {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if e.state != Connected || !e.link.Permission.Control {
		return
	}
	if in.Kind == "key" || in.Kind == "mouse_button" {
		pressed := button{kind: in.Kind}
		if in.Code != nil && in.Kind == "key" {
			pressed.code = *in.Code
		} else {
			pressed.code = uint16(*in.Button)
		}
		if *in.Down {
			if len(e.pressed) >= 256 {
				return
			}
			e.pressed[pressed] = struct{}{}
		} else {
			delete(e.pressed, pressed)
		}
	}
	m.sendInput(e, data)
}

func (m *Manager) sendInput(e *entry, event json.RawMessage) {
	b, err := json.Marshal(inputFrame{SessionID: e.id, Event: event})
	if err == nil {
		m.sink.Broadcast(ipc.Host, ipc.Input, b)
	}
}

func (m *Manager) release(e *entry) {
	for k := range e.pressed {
		down := false
		in := inputEvent{Kind: k.kind, Down: &down}
		if k.kind == "key" {
			in.Code = &k.code
		} else {
			b := uint8(k.code)
			in.Button = &b
		}
		raw, _ := json.Marshal(in)
		m.sendInput(e, raw)
	}
	clear(e.pressed)
}
