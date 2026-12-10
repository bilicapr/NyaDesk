package session

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"strings"
	"sync/atomic"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
)

// tlsVersionName renders a TLS version for connection diagnostics.
func tlsVersionName(v uint16) string {
	switch v {
	case tls.VersionTLS13:
		return "TLS1.3"
	case tls.VersionTLS12:
		return "TLS1.2"
	default:
		return fmt.Sprintf("0x%04x", v)
	}
}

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
		ok := e != nil && e.role == role && e.state == Connected && e.link != nil && e.link.Permission.Control && !e.viewOnly && !e.controlRevoked.Load()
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
	m.log.Debug("requesting keyframe from host", "session_id", e.id, "reason", "encoder recovery")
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
	m.log.Debug("abr immediate congestion feedback", "session_id", e.id,
		"cause", "video_queue_full", "video_queue_len", len(e.video),
		"host_dropped", e.hostDropped.Load(), "rtt_ms", math.Round(rttMs*10)/10,
		"congested", true, "write_ms", 0)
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

func (m *Manager) connected(e *entry, link *quicx.Session, videoCodecs []string) {
	m.mu.Lock()
	e.videoCodecs = videoCodecs
	if !m.move(e, Connected, nil, "authorization succeeded") {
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
	m.log.Info("quic link ended", "session_id", e.id, "role", e.role,
		"transport", e.transport, "addr", e.addr, "error", err)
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
		writeMaxAt atomic.Int64
	)
	m.workers.Go(func() {
		ticker := time.NewTicker(1 * time.Second)
		defer ticker.Stop()
		idleLogged := false
		ticks := 0
		prevRemote := link.Conn.RemoteAddr().String()
		var prevDropped uint64
		linkStats := func(totalDropped uint64, qLen int, rttMs float64) {
			if cur := link.Conn.RemoteAddr().String(); cur != prevRemote {
				m.log.Info("quic connection migrated", "session_id", e.id, "role", e.role,
					"transport", e.transport, "from", prevRemote, "to", cur)
				prevRemote = cur
			}
			if ticks%10 != 0 {
				return
			}
			st := link.Conn.ConnectionState()
			m.log.Info("quic connection stats", "session_id", e.id, "role", e.role,
				"transport", e.transport, "remote_addr", prevRemote,
				"quic_version", st.Version.String(),
				"tls_version", tlsVersionName(st.TLS.Version),
				"used_0rtt", st.Used0RTT, "gso", st.GSO,
				"rtt_ms", math.Round(rttMs*10)/10,
				"video_queue_len", qLen, "host_dropped", totalDropped)
		}
		for {
			select {
			case <-e.ctx.Done():
				return
			case <-link.Conn.Context().Done():
				return
			case <-ticker.C:
				ticks++
				frames := vidFrames.Swap(0)
				bytes := vidBytes.Swap(0)
				wSum := writeUsSum.Swap(0)
				wMax := writeUsMax.Swap(0)
				maxAt := writeMaxAt.Swap(0)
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
				congested := avgMs > 25.0 || maxMs > 80.0 || qLen >= 3 || droppedDelta > 0
				causes := make([]string, 0, 4)
				if avgMs > 25.0 {
					causes = append(causes, "avg_write_ms")
				}
				if maxMs > 80.0 {
					causes = append(causes, "max_write_ms")
				}
				if qLen >= 3 {
					causes = append(causes, "video_queue_len")
				}
				if droppedDelta > 0 {
					causes = append(causes, "dropped_frames")
				}
				congestionCause := "none"
				if len(causes) > 0 {
					congestionCause = strings.Join(causes, ",")
				}

				// Emit structured ABR / congestion feedback to Host per locked contract #13.
				abrSent := false
				if e.role == ipc.Host && (frames > 0 || droppedDelta > 0 || qLen > 0) {
					abrSent = true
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
						linkStats(totalDropped, qLen, rttMs)
						continue
					}
					idleLogged = true
				} else {
					idleLogged = false
				}
				maxWriteAt := ""
				if maxAt > 0 {
					maxWriteAt = time.UnixMilli(maxAt).Format(time.RFC3339Nano)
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
					"quic_wr_max_at", maxWriteAt,
					"abr_avg_ms", math.Round(avgMs*10)/10,
					"abr_max_ms", math.Round(maxMs*10)/10,
					"abr_q_len", qLen,
					"abr_dropped_delta", droppedDelta,
					"abr_congested", congested,
					"abr_cause", congestionCause,
					"abr_feedback_sent", abrSent,
				)
				linkStats(totalDropped, qLen, rttMs)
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
			// Control bodies are peer-supplied: decode defensively before touching the
			// payload. A literal "null" unmarshals into a nil map and panics on the
			// session_id assignment, so reject anything that is not a JSON object.
			payload, err := quicx.ParseControlObject(raw)
			if err != nil {
				m.log.Warn("rejected control payload", "session_id", e.id, "role", e.role,
					"bytes", len(raw), "error", err)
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
		m.mu.Lock()
		inputAllowed := link.Permission.Control && !e.viewOnly && !e.controlRevoked.Load()
		m.mu.Unlock()
		if inputAllowed {
			m.workers.Go(func() { failures <- writeInputLoop(e, link) })
		}
	} else {
		m.workers.Go(func() {
			failures <- writeQueued(e, e.video, func(data []byte) error {
				t0 := time.Now()
				err := link.WriteVideo(data)
				if err == nil {
					us := uint64(time.Since(t0).Microseconds())
					nowMs := time.Now().UnixMilli()
					vidFrames.Add(1)
					vidBytes.Add(uint64(len(data)))
					writeUsSum.Add(us)
					for {
						cur := writeUsMax.Load()
						if us <= cur {
							break
						}
						if writeUsMax.CompareAndSwap(cur, us) {
							writeMaxAt.Store(nowMs)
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
		if e.controlRevoked.Load() {
			// Control was revoked mid-session: shed queued input and park this
			// loop until the session ends, then report through the normal path.
			select {
			case <-e.ctx.Done():
				return e.ctx.Err()
			case <-e.mouseNotify:
			}
			continue
		}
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

// controlClassActions change the host encoder or input surface. They require an
// actual keyboard/mouse control grant; a view-only session must not be able to
// reconfigure the encoder or trigger IDR storms.
var controlClassActions = map[string]struct{}{
	"quality":       {},
	"screen":        {},
	"list_monitors": {},
	"force_idr":     {},
}

// controlActionName extracts the normalized action from a session.control body.
// Bodies without a readable action string yield "".
func controlActionName(data json.RawMessage) string {
	var probe struct {
		Action string `json:"action"`
	}
	if err := json.Unmarshal(data, &probe); err != nil {
		return ""
	}
	return strings.ToLower(strings.TrimSpace(probe.Action))
}

// controlClassAction reports the normalized action name and whether it belongs
// to the control-class set. Bodies without a readable action string are left to
// the endpoints (clipboard, stats, ... stay view-level).
func controlClassAction(data json.RawMessage) (string, bool) {
	action := controlActionName(data)
	_, control := controlClassActions[action]
	return action, control
}

func (m *Manager) SendControl(role, id string, data json.RawMessage) error {
	m.mu.Lock()
	e := m.sessions[id]
	var link *quicx.Session
	viewOnly := false
	revokedNow := false
	if e != nil && e.role == role && e.state == Connected {
		link = e.link
		viewOnly = e.viewOnly
		// control_revoked is a one-way downgrade issued by the local UI
		// (controller stops driving) or the local host (controlled side takes
		// the input surface back). Latch it so no input crosses the link in
		// either direction from now on, then keep forwarding it to the peer.
		if controlActionName(data) == "control_revoked" && !e.controlRevoked.Swap(true) {
			revokedNow = true
			if role == ipc.UI {
				e.viewOnly = true
			}
		}
	}
	m.mu.Unlock()
	if link == nil {
		return errors.New("session not connected")
	}
	if revokedNow {
		m.log.Info("local control revoked; input path closed", "session_id", id, "role", role)
		m.sink.Event(role, "session.permission", struct {
			SessionID string `json:"session_id"`
			quicx.Permission
		}{id, quicx.Permission{View: true, Control: false}})
	}
	if action, control := controlClassAction(data); control && (viewOnly || !link.Permission.Control) {
		m.log.Warn("session.control denied: view-only session", "session_id", id, "role", role, "action", action)
		return errors.New("session is view-only; control action denied")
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
	if e.state != Connected || e.link == nil || !e.link.Permission.Control || e.controlRevoked.Load() {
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
