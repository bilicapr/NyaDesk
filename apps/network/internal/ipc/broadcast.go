package ipc

import (
	"encoding/json"
	"log/slog"
	"time"
)

// isMediaKind reports whether kind travels on a media connection rather than a
// control connection (video, audio and file data share the media pipe).
func isMediaKind(kind byte) bool { return kind == Video || kind == Audio || kind == File }

// reliableSendTimeout bounds how long a file frame may wait for room in a media
// peer's outgoing queue. File data must not be silently dropped like video or
// audio; a stalled host costs one slow chunk, not a corrupted transfer.
const reliableSendTimeout = 10 * time.Second

func (s *Server) Broadcast(role string, kind byte, data []byte) {
	var videoDropped bool
	media := isMediaKind(kind)
	s.mu.Lock()
	if media && !s.hasControlLocked(role) {
		s.mu.Unlock()
		return
	}
	for p := range s.peers {
		if p.role != "" && (role == "" || p.role == role) && p.media == media {
			if !p.send(kind, data) {
				n := s.Dropped.Add(1)
				if kind == Video {
					videoDropped = true
					if n == 1 || n%10 == 0 {
						slog.Warn("ipc video frame dropped (receiver queue full)", "role", p.role, "queue_cap", cap(p.queue), "total_dropped", n)
					}
				} else if n == 1 || n%20 == 0 {
					slog.Warn("ipc frame dropped (receiver queue full)", "role", p.role, "kind", kind, "queue_cap", cap(p.queue), "total_dropped", n)
				}
			}
		}
	}
	s.mu.Unlock()
	if videoDropped && s.dropHandler != nil {
		s.dropHandler.VideoDropped(role, data)
	}
}

// BroadcastReliable delivers a media frame that must not be dropped when a
// peer's outgoing queue is momentarily full (file transfer). It blocks each
// recipient up to reliableSendTimeout and is never called while holding the
// server lock, so a slow host never stalls video or control broadcasts.
func (s *Server) BroadcastReliable(role string, kind byte, data []byte) {
	s.mu.Lock()
	if isMediaKind(kind) && !s.hasControlLocked(role) {
		s.mu.Unlock()
		return
	}
	peers := make([]*peer, 0, len(s.peers))
	for p := range s.peers {
		if p.role != "" && (role == "" || p.role == role) && p.media {
			peers = append(peers, p)
		}
	}
	s.mu.Unlock()
	for _, p := range peers {
		if !p.sendReliable(kind, data, reliableSendTimeout) {
			n := s.Dropped.Add(1)
			if n == 1 || n%20 == 0 {
				slog.Warn("ipc reliable frame dropped", "role", p.role, "kind", kind,
					"queue_cap", cap(p.queue), "total_dropped", n)
			}
		}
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

// maxEventFrame is the outbound budget for control events. It stays below
// MaxControl so JSON escaping growth in a peer-controlled event can never make
// WriteFrame fail and tear down the receiving role's pipe. Oversized events are
// dropped and counted, never treated as a transport failure.
const maxEventFrame = 60 << 10

func (s *Server) Event(role, event string, data any) {
	b, err := json.Marshal(struct {
		Event string `json:"event"`
		Data  any    `json:"data"`
	}{event, data})
	if err == nil && len(b) > maxEventFrame {
		n := s.EventDropped.Add(1)
		if n == 1 || n%100 == 0 {
			slog.Warn("ipc event dropped: exceeds control frame budget", "role", role, "event", event,
				"bytes", len(b), "limit", maxEventFrame, "total_dropped", n)
		}
		return
	}
	if err == nil {
		s.Broadcast(role, Control, b)
	}
}
