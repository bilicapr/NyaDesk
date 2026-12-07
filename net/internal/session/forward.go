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

// inputFrameDirect decodes SessionID + InputEvent in a single json.Unmarshal pass,
// eliminating 2 redundant JSON unmarshals on the hot UI->QUIC input path.
type inputFrameDirect struct {
	SessionID string           `json:"session_id"`
	Event     quicx.InputEvent `json:"event"`
	RawEvent  json.RawMessage  `json:"-"`
}

type inputEvent = quicx.InputEvent

type button struct {
	kind string
	code uint16
}

type netFeedbackEvent struct {
	SessionID     string  `json:"session_id"`
	RTTMs         float64 `json:"rtt_ms"`
	WriteMs       float64 `json:"write_ms"`
	VideoQueueLen int     `json:"video_queue_len"`
	Dropped       uint64  `json:"dropped"`
	Congested     bool    `json:"congested"`
}

func validateInput(in *inputEvent) bool {
	switch in.Kind {
	case "key":
		return in.Code != nil && in.Down != nil
	case "mouse_button":
		return in.Button != nil && *in.Button != 0 && in.Down != nil
	case "mouse_move":
		return in.Screen != nil && normalized(in.X) && normalized(in.Y)
	case "wheel":
		return in.DX != nil && in.DY != nil && !math.IsInf(*in.DX, 0) && !math.IsInf(*in.DY, 0)
	case "key_text":
		return in.Text != nil
	default:
		return false
	}
}

func parseInput(raw []byte) (inputEvent, bool) {
	var in inputEvent
	if err := json.Unmarshal(raw, &in); err != nil {
		return in, false
	}
	return in, validateInput(&in)
}

func normalized(v *float64) bool { return v != nil && *v >= 0 && *v <= 1 }

func (m *Manager) Frame(role string, kind byte, data []byte) {
	switch {
	case role == ipc.Host && kind == ipc.Video && len(data) >= ipc.VideoHeader:
		n := binary.LittleEndian.Uint64(data)
		var e *entry
		m.mu.Lock()
		for _, cand := range m.sessions {
			if cand.number == n && cand.role == role && cand.state == Connected {
				e = cand
				break
			}
		}
		m.mu.Unlock()
		if e == nil {
			return
		}
		m.enqueueHostVideo(e, data)
		return
	case role == ipc.UI && kind == ipc.Input:
		var frame inputFrameDirect
		if json.Unmarshal(data, &frame) != nil || !validateInput(&frame.Event) {
			return
		}
		m.mu.Lock()
		e := m.sessions[frame.SessionID]
		ok := e != nil && e.role == role && e.state == Connected && e.link != nil && e.link.Permission.Control && !e.viewOnly
		m.mu.Unlock()
		if !ok {
			return
		}
		qi := queuedInput{ev: frame.Event}
		// High-frequency mouse_move uses latest-wins coalescing so it can NEVER
		// overflow queues or kill the session under transient QUIC congestion.
		if frame.Event.Kind == "mouse_move" {
			e.mouseMu.Lock()
			e.latestMouse = &qi
			e.mouseMu.Unlock()
			select {
			case e.mouseNotify <- struct{}{}:
			default:
			}
			return
		}
		select {
		case e.input <- qi:
		default:
			// Critical input queue (cap 256) saturated during severe stall: log and shed
			// rather than terminating the remote session with a spurious PERMISSION_DENIED.
			m.log.Warn("ui critical input queue full; shedding event", "session_id", e.id, "kind", frame.Event.Kind)
		}
	}
}

// enqueueHostVideo applies bounded backpressure and GOP-clean shedding:
// when the QUIC send queue is saturated, non-keyframes are dropped cleanly and
// Host is notified via force_idr + session.net_feedback so the encoder drops
// bitrate and emits a fresh IDR without blocking IPC or corrupting the GOP.
func (m *Manager) enqueueHostVideo(e *entry, data []byte) {
	isKey := data[16]&ipc.FlagKeyframe != 0
	if e.hostAwaitIDR.Load() {
		if !isKey {
			e.hostDropped.Add(1)
			return
		}
		e.hostAwaitIDR.Store(false)
	}
	select {
	case e.video <- data:
		return
	default:
	}
	if isKey {
		// Make room for a fresh keyframe by draining stale queued frames.
		drained := uint64(0)
		for {
			select {
			case <-e.video:
				drained++
			default:
				goto sendKey
			}
		}
	sendKey:
		if drained > 0 {
			e.hostDropped.Add(drained)
		}
		select {
		case e.video <- data:
		case <-e.ctx.Done():
		}
		return
	}
	// Non-keyframe encountered full queue: drop and await a fresh IDR to avoid mid-GOP corruption.
	e.hostDropped.Add(1)
	e.hostAwaitIDR.Store(true)
	m.requestHostIDR(e)
	m.emitImmediateCongestion(e)
}

func (m *Manager) requestHostIDR(e *entry) {
	now := time.Now()
	e.idrMu.Lock()
	if now.Sub(e.lastIDRSent) < 400*time.Millisecond {
		e.idrMu.Unlock()
		return
	}
	e.lastIDRSent = now
	e.idrMu.Unlock()
	m.sink.Event(ipc.Host, "session.control", map[string]any{
		"session_id": e.id,
		"action":     "force_idr",
	})
}

func (m *Manager) emitImmediateCongestion(e *entry) {
	now := time.Now()
	e.idrMu.Lock()
	if now.Sub(e.lastFBNotify) < 250*time.Millisecond {
		e.idrMu.Unlock()
		return
	}
	e.lastFBNotify = now
	e.idrMu.Unlock()
	rttMs := float64(e.lastRTTUs.Load()) / 1000.0
	m.sink.Event(ipc.Host, "session.net_feedback", netFeedbackEvent{
		SessionID:     e.id,
		RTTMs:         math.Round(rttMs*10) / 10,
		WriteMs:       0,
		VideoQueueLen: len(e.video),
		Dropped:       e.hostDropped.Load(),
		Congested:     true,
	})
}

// VideoDropped implements ipc.VideoDropHandler: when the UI media IPC queue drops
// a video frame due to a slow decoder/UI, mark the session as awaiting IDR and
// send a debounced force_idr control message over QUIC stream 0 to Host.
func (m *Manager) VideoDropped(role string, data []byte) {
	if role != ipc.UI || len(data) < ipc.VideoHeader {
		return
	}
	n := binary.LittleEndian.Uint64(data)
	var (
		e    *entry
		link *quicx.Session
	)
	m.mu.Lock()
	for _, cand := range m.sessions {
		if cand.number == n && cand.role == ipc.UI && cand.state == Connected {
			e = cand
			link = cand.link
			break
		}
	}
	m.mu.Unlock()
	if e == nil || link == nil {
		return
	}
	e.uiAwaitIDR.Store(true)
	now := time.Now()
	e.idrMu.Lock()
	if now.Sub(e.lastIDRSent) < 400*time.Millisecond {
		e.idrMu.Unlock()
		return
	}
	e.lastIDRSent = now
	e.idrMu.Unlock()
	go func() {
		_ = link.SendControl(json.RawMessage(`{"action":"force_idr"}`))
	}()
}

func (m *Manager) connected(e *entry, link *quicx.Session) {
	m.mu.Lock()
	if !m.move(e, Connected, nil) {
		m.mu.Unlock()
		return
	}
	e.link = link
	perm := quicx.Permission{View: link.Permission.View, Control: link.Permission.Control && !e.viewOnly}
	m.mu.Unlock()
	m.sink.Event(e.role, "session.permission", struct {
		SessionID string `json:"session_id"`
		quicx.Permission
	}{e.id, perm})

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
	if errors.Is(err, quicx.ErrVideoWriteTimeout) {
		m.finish(e, fault(WriteTimeout, err))
		return
	}
	var idleErr *quic.IdleTimeoutError
	var trErr *quic.TransportError
	if errors.As(err, &idleErr) || errors.As(err, &trErr) {
		m.finish(e, fault(NetworkLost, err))
		return
	}
	m.finish(e, fault(NetworkLost, err))
}

func (m *Manager) workersForLink(e *entry, link *quicx.Session, failures chan<- error) {
	var (
		vidFrames  atomic.Uint64
		vidBytes   atomic.Uint64
		writeUsSum atomic.Uint64
		writeUsMax atomic.Uint64
	)
	m.workers.Go(func() {
		ticker := time.NewTicker(1 * time.Second)
		defer ticker.Stop()
		idleLogged := false
		var prevDropped uint64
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
				totalDropped := e.hostDropped.Load()
				droppedDelta := totalDropped - prevDropped
				prevDropped = totalDropped
				qLen := len(e.video)
				avgMs := 0.0
				if frames > 0 {
					avgMs = float64(wSum) / float64(frames) / 1000.0
				}
				maxMs := float64(wMax) / 1000.0
				rttMs := float64(e.lastRTTUs.Load()) / 1000.0

				// Emit structured ABR / congestion feedback to Host per locked contract #13.
				if e.role == ipc.Host && (frames > 0 || droppedDelta > 0 || qLen > 0) {
					congested := avgMs > 25.0 || maxMs > 80.0 || qLen >= 3 || droppedDelta > 0
					m.sink.Event(ipc.Host, "session.net_feedback", netFeedbackEvent{
						SessionID:     e.id,
						RTTMs:         math.Round(rttMs*10) / 10,
						WriteMs:       math.Round(avgMs*10) / 10,
						VideoQueueLen: qLen,
						Dropped:       totalDropped,
						Congested:     congested,
					})
				}

				if frames == 0 {
					if idleLogged {
						continue
					}
					idleLogged = true
				} else {
					idleLogged = false
				}
				m.log.Info("[NET-PERF]",
					"session_id", e.id,
					"role", e.role,
					"transport", e.transport,
					"addr", e.addr,
					"vid_fps", frames,
					"vid_kbps", int64(float64(bytes)*8.0/1000.0),
					"q_len", qLen,
					"dropped", totalDropped,
					"rtt_ms", math.Round(rttMs*10)/10,
					"quic_wr_avg_ms", math.Round(avgMs*10)/10,
					"quic_wr_max_ms", math.Round(maxMs*10)/10,
				)
			}
		}
	})
	m.workers.Go(func() {
		failures <- link.ServeControl(func(d time.Duration) {
			e.lastRTTUs.Store(d.Microseconds())
			m.sink.Event(e.role, "session.stats", struct {
				SessionID string  `json:"session_id"`
				RTTMs     float64 `json:"rtt_ms"`
				Addr      string  `json:"addr,omitempty"`
				Transport string  `json:"transport,omitempty"`
			}{e.id, float64(d.Microseconds()) / 1000.0, e.addr, e.transport})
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
			m.workers.Go(func() { failures <- writeInputLoop(e, link) })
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

func writeInputLoop(e *entry, link *quicx.Session) error {
	takeMouse := func() *queuedInput {
		e.mouseMu.Lock()
		m := e.latestMouse
		e.latestMouse = nil
		e.mouseMu.Unlock()
		return m
	}
	for {
		// Prioritize critical input events (key/button/wheel) ahead of coalesced mouse_move.
		select {
		case qi := <-e.input:
			if err := link.WriteInputEvent(&qi.ev, qi.raw); err != nil {
				return err
			}
			continue
		default:
		}
		select {
		case <-e.ctx.Done():
			return e.ctx.Err()
		case qi := <-e.input:
			if err := link.WriteInputEvent(&qi.ev, qi.raw); err != nil {
				return err
			}
		case <-e.mouseNotify:
			if m := takeMouse(); m != nil {
				if err := link.WriteInputEvent(&m.ev, m.raw); err != nil {
					return err
				}
			}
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
	if len(data) < ipc.VideoHeader || binary.LittleEndian.Uint64(data) != e.number {
		return
	}
	if e.uiAwaitIDR.Load() {
		if data[16]&ipc.FlagKeyframe == 0 {
			return
		}
		e.uiAwaitIDR.Store(false)
	}
	m.mu.Lock()
	connected := e.state == Connected
	m.mu.Unlock()
	if connected {
		m.sink.Broadcast(ipc.UI, ipc.Video, data)
	}
}

func (m *Manager) deliverInput(e *entry, data json.RawMessage) {
	in, ok := parseInput(data)
	if !ok {
		return
	}
	m.mu.Lock()
	if e.state != Connected || e.link == nil || !e.link.Permission.Control {
		m.mu.Unlock()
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
				m.mu.Unlock()
				return
			}
			e.pressed[pressed] = struct{}{}
		} else {
			delete(e.pressed, pressed)
		}
	}
	id := e.id
	m.mu.Unlock()
	m.sendInputWithID(id, data, in.Kind == "mouse_move")
}

func (m *Manager) sendInputWithID(sessionID string, event json.RawMessage, coalescable bool) {
	b, err := json.Marshal(inputFrame{SessionID: sessionID, Event: event})
	if err != nil {
		return
	}
	if coalescable {
		if cs, ok := m.sink.(CoalescedSink); ok {
			cs.BroadcastCoalesced(ipc.Host, ipc.Input, b)
			return
		}
	}
	m.sink.Broadcast(ipc.Host, ipc.Input, b)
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
		m.sendInputWithID(e.id, raw, false)
	}
	clear(e.pressed)
}
