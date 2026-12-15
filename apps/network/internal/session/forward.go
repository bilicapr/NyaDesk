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
	// Transport tells Host which path carried this sample. A relayed session
	// has a structural latency floor (one extra hop through the Worker), so the
	// raw RTT and the dropped-frame count are not congestion signals there: the
	// drops are the *result* of the relay's throughput ceiling, and feeding them
	// back turned ABR into the 8000→1200→2131→819 kbps sawtooth.
	Transport string `json:"transport,omitempty"`
}

// relayCongestedFloorRTTMs is the RTT above which a relayed path is considered
// merely slow rather than congested. Queued RTT on a relayed session routinely
// exceeds 1 s while the path is still delivering every frame the ceiling allows.
const relayCongestedFloorRTTMs = 3000.0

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
	case role == ipc.Host && kind == ipc.Audio && len(data) >= ipc.AudioFrameOverhead:
		n := binary.LittleEndian.Uint64(data)
		var (
			e       *entry
			audioOK bool
		)
		m.mu.Lock()
		for _, cand := range m.sessions {
			if cand.number == n && cand.role == role && cand.state == Connected {
				e = cand
				audioOK = cand.link != nil && cand.link.AudioAvailable() && !cand.audioOff.Load()
				break
			}
		}
		m.mu.Unlock()
		if e == nil {
			return
		}
		if !audioOK {
			e.audioDropped.Add(1)
			return
		}
		m.enqueueHostAudio(e, data[ipc.AudioSessionPrefix:])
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

// enqueueHostAudio queues one QUIC audio frame (length prefix + header + PCM)
// for the session's audio writer. The queue is small and lossy by design: a
// slow audio stream drops whole frames and never blocks the video path.
func (m *Manager) enqueueHostAudio(e *entry, frame []byte) {
	drop := func() {
		n := e.audioDropped.Add(1)
		if n == 1 || n%100 == 0 {
			m.log.Debug("host audio frame dropped", "session_id", e.id, "total_dropped", n)
		}
	}
	if len(frame) < 4+ipc.AudioHeader {
		drop()
		return
	}
	size := binary.LittleEndian.Uint32(frame[:4])
	if size < ipc.AudioHeader || size > ipc.MaxAudioFrame || int(size) != len(frame)-4 {
		drop()
		return
	}
	if e.audioOff.Load() {
		drop()
		return
	}
	select {
	case e.audio <- frame:
	default:
		drop()
	}
}

func (m *Manager) requestHostIDR(e *entry) {
	now := time.Now()
	// An IDR is a whole intra frame; on a ~2 Mbit/s relay each one costs well
	// over half a second of the path. Requesting them every 400 ms kept the
	// link permanently busy with keyframes, which is most of why the relayed
	// session sat at 1807 ms of queued delay.
	throttle := 400 * time.Millisecond
	if e.transport == "relay" {
		throttle = 2 * time.Second
	}
	e.idrMu.Lock()
	if now.Sub(e.lastIDRSent) < throttle {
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
		Transport:     e.transport,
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
	e.peerPlatform = link.PeerPlatform()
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
				// A relayed path has a structural latency floor and a throughput
				// ceiling that Host cannot raise. Reporting its dropped frames as
				// congestion made ABR chase its own tail: frames dropped because
				// the relay was full were read as a signal to lower the bitrate,
				// and every lowered bitrate freed room for the next step-up. Judge
				// a relay by whether the queue keeps backing up, not by counters
				// that the ceiling itself produces.
				relayed := e.transport == "relay"
				droppedIsSignal := !relayed
				congested := avgMs > 25.0 || maxMs > 80.0 || qLen >= 3 ||
					(droppedIsSignal && droppedDelta > 0)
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
				if droppedIsSignal && droppedDelta > 0 {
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
						Transport:     e.transport,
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
					"audio_dropped", e.audioDropped.Load(),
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
			action := controlActionName(raw)
			// control_revoked is a one-way downgrade issued by either side. Latch
			// it on receipt exactly like the local SendControl path does, so a
			// peer-initiated revocation cannot be ignored by this side: no more
			// input/control leaves the link and the UI is told the new permission.
			if action == "control_revoked" {
				m.handlePeerControlRevoked(e, link)
			}
			// The receiver must enforce permissions for inbound frames too; the
			// sender-side checks alone are not a security boundary. File transfer
			// is control-level (protocol.md §2.6): a view-only grant must not reach
			// the local host, and a controller cancel must abort the stream that is
			// currently being read.
			if e.role == ipc.Host {
				if isFileAction(action) {
					if !link.Permission.Control {
						m.log.Debug("dropped file control without control permission",
							"session_id", e.id, "action", action)
						return
					}
					if action == "file_cancel" || action == "file_reject" {
						link.AbortFileStream()
					}
				} else if _, isControl := controlClassActions[action]; isControl && !link.Permission.Control {
					// A view-only peer can still send raw control frames; drop the
					// ones that operate the encoder, display selection, clipboard or
					// host power before they reach the local host. force_idr/audio are
					// view-level and intentionally stay allowed.
					m.log.Debug("dropped control-class action without control permission",
						"session_id", e.id, "action", action)
					return
				}
			}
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
		if link.AudioAvailable() {
			// Audio is view-level: a broken audio stream must never end the
			// session, so this worker reports nothing to failures.
			m.workers.Go(func() {
				err := link.ReadAudio(func(frame []byte) { m.deliverAudio(e, frame) })
				if err != nil && e.ctx.Err() == nil && link.Conn.Context().Err() == nil {
					m.log.Warn("ui audio stream ended", "session_id", e.id, "error", err)
				}
			})
		}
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
		if link.AudioAvailable() {
			m.workers.Go(func() { m.writeHostAudio(e, link) })
		}
		if link.Permission.Control && link.AudioAvailable() && !e.viewOnly {
			// The file stream is the first post-negotiation stream, so this loop
			// only starts once every fixed media stream (including audio) has
			// been accepted and can never reorder them.
			m.workers.Go(func() { m.readHostFile(e, link) })
		}
		if link.Permission.Control && link.InputExpected() {
			m.workers.Go(func() { failures <- link.ReadInput(e.ctx, func(data json.RawMessage) { m.deliverInput(e, data) }) })
		}
	}
}

// writeHostAudio drains the per-session audio queue into the QUIC audio stream.
// Failures disable audio for this session only: video and control keep running.
func (m *Manager) writeHostAudio(e *entry, link *quicx.Session) {
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-link.Conn.Context().Done():
			return
		case frame := <-e.audio:
			if e.audioOff.Load() {
				continue
			}
			if err := link.WriteAudio(frame); err != nil {
				e.audioOff.Store(true)
				if e.ctx.Err() != nil || link.Conn.Context().Err() != nil {
					return
				}
				m.log.Warn("host audio stream write failed; audio disabled for session",
					"session_id", e.id, "error", err)
				return
			}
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

// controlClassActions operate the host encoder, input surface, clipboard or
// power state. They require an actual keyboard/mouse control grant; a view-only
// session must not be able to reconfigure the encoder, switch displays, write
// the clipboard or lock/power off the monitor. The set mirrors the actions that
// rust-host gates with has_effective_control in remote_control.rs. force_idr and
// audio are view-level and deliberately not listed.
var controlClassActions = map[string]struct{}{
	"quality":            {},
	"screen":             {},
	"list_monitors":      {},
	"clipboard":          {},
	"clipboard_sync":     {},
	"lock_on_disconnect": {},
	"lock_screen":        {},
	"monitor_power":      {},
}

// handlePeerControlRevoked latches an inbound control_revoked frame. The first
// revocation downgrades this side to view-only, stops any in-flight file
// transfer on the host and emits session.permission to the local UI. Later
// revocations are idempotent and do not emit the event again.
func (m *Manager) handlePeerControlRevoked(e *entry, link *quicx.Session) {
	// Swap reports the previous value: the first revocation latches and runs
	// the downgrade, later ones are idempotent no-ops.
	if e.controlRevoked.Swap(true) {
		return
	}
	if e.role == ipc.Host {
		link.AbortFileStream()
	}
	m.mu.Lock()
	if e.role == ipc.UI {
		e.viewOnly = true
	}
	m.mu.Unlock()
	m.log.Info("peer control revoked; input path closed", "session_id", e.id, "role", e.role)
	m.sink.Event(e.role, "session.permission", struct {
		SessionID string `json:"session_id"`
		quicx.Permission
	}{e.id, quicx.Permission{View: true, Control: false}})
}

// forceIDRMinInterval rate-limits view-level key-frame requests. A viewer must
// be able to ask for a key frame (first frame after connect/rotate/reconnect),
// but an unmetered force_idr stream would let any viewer trigger IDR storms.
const forceIDRMinInterval = time.Second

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

func (m *Manager) SendControl(role, id string, data json.RawMessage) error {
	action := controlActionName(data)
	m.mu.Lock()
	e := m.sessions[id]
	var link *quicx.Session
	viewOnly := false
	revokedNow := false
	throttled := false
	if e != nil && e.role == role && e.state == Connected {
		link = e.link
		viewOnly = e.viewOnly
		// control_revoked is a one-way downgrade issued by the local UI
		// (controller stops driving) or the local host (controlled side takes
		// the input surface back). Latch it so no input crosses the link in
		// either direction from now on, then keep forwarding it to the peer.
		if action == "control_revoked" && !e.controlRevoked.Swap(true) {
			revokedNow = true
			if role == ipc.UI {
				e.viewOnly = true
			}
		}
		// force_idr is view-level: a viewer must be able to ask for a key frame
		// after connect, rotation or reconnect. Meter it instead of denying.
		if action == "force_idr" {
			now := time.Now()
			if !e.lastForceIDR.IsZero() && now.Sub(e.lastForceIDR) < forceIDRMinInterval {
				throttled = true
			} else {
				e.lastForceIDR = now
			}
		}
	}
	m.mu.Unlock()
	if link == nil {
		return errors.New("session not connected")
	}
	if throttled {
		m.log.Debug("force_idr rate-limited", "session_id", id, "role", role)
		return nil
	}
	if revokedNow {
		m.log.Info("local control revoked; input path closed", "session_id", id, "role", role)
		if role == ipc.Host {
			link.AbortFileStream()
		}
		m.sink.Event(role, "session.permission", struct {
			SessionID string `json:"session_id"`
			quicx.Permission
		}{id, quicx.Permission{View: true, Control: false}})
	}
	if _, control := controlClassActions[action]; control && (viewOnly || !link.Permission.Control) {
		m.log.Warn("session.control denied: view-only session", "session_id", id, "role", role, "action", action)
		return errors.New("session is view-only; control action denied")
	}
	if isFileAction(action) {
		if !fileControlAllowed(link, viewOnly) {
			// protocol.md §2.6: file transfer requires an effective control
			// grant. Drop locally (never forward) and tell the caller.
			m.log.Debug("file control denied: session lacks control permission",
				"session_id", id, "role", role, "action", action)
			return errors.New("file transfer is disabled for this session")
		}
		if role == ipc.Host {
			switch action {
			case "file_accept":
				// Arm the stream accept loop before the peer can possibly open
				// the file stream (it learns of the accept only through this
				// very control message).
				if err := link.ExpectFileStream(); err != nil {
					m.log.Debug("file_accept dropped: file stream unavailable",
						"session_id", id, "error", err)
					return nil
				}
			case "file_reject", "file_cancel", "file_done":
				link.AbortFileStream()
			}
		}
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

// deliverAudio prefixes one received QUIC audio frame with the session number
// and forwards it to the controller UI over the media IPC connection.
func (m *Manager) deliverAudio(e *entry, frame []byte) {
	if len(frame) < 4+ipc.AudioHeader || len(frame) > 4+ipc.MaxAudioFrame {
		return
	}
	payload := make([]byte, ipc.AudioSessionPrefix+len(frame))
	binary.LittleEndian.PutUint64(payload[:ipc.AudioSessionPrefix], e.number)
	copy(payload[ipc.AudioSessionPrefix:], frame)
	m.mu.Lock()
	connected := e.state == Connected
	m.mu.Unlock()
	if connected {
		m.sink.Broadcast(ipc.UI, ipc.Audio, payload)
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
