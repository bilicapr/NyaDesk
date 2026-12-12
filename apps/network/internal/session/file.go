package session

import (
	"context"
	"encoding/binary"
	"errors"

	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
)

// ReliableSink is an optional Sink extension for media frames that must not be
// dropped under transient queue pressure (file transfer chunks). The desktop
// IPC server implements it by waiting briefly for queue space.
type ReliableSink interface {
	BroadcastReliable(role string, kind byte, data []byte)
}

// fileControlActions are the protocol.md §2.6 session.control actions.
var fileControlActions = map[string]struct{}{
	"file_send":   {},
	"file_accept": {},
	"file_reject": {},
	"file_cancel": {},
	"file_done":   {},
}

func isFileAction(action string) bool {
	_, ok := fileControlActions[action]
	return ok
}

// fileControlAllowed reports whether a session may take part in a file
// transfer. protocol.md §2.6 requires an effective control grant, and a
// view-only controller can never send files.
func fileControlAllowed(link *quicx.Session, viewOnly bool) bool {
	return link != nil && link.Permission.Control && !viewOnly
}

// OpenFileStream opens the controller-side QUIC file stream for a connected ui
// session. The mobile engine calls it as soon as the host's file_accept
// arrives; the returned sender carries the 64 KiB chunk limit and 2 GiB cap.
func (m *Manager) OpenFileStream(id string) (*quicx.FileSender, error) {
	m.mu.Lock()
	e := m.sessions[id]
	var link *quicx.Session
	allowed := e != nil && e.role == ipc.UI && e.state == Connected &&
		fileControlAllowed(e.link, e.viewOnly)
	if allowed {
		link = e.link
	}
	m.mu.Unlock()
	if !allowed {
		return nil, errors.New("session is not connected with file transfer permission")
	}
	return link.OpenFileStream()
}

// deliverFile forwards one received file chunk to the host role as a media IPC
// kind 6 frame: u64 LE session number + raw bytes. A nil chunk is the EOF
// marker (length == ipc.FileSessionPrefix).
func (m *Manager) deliverFile(e *entry, chunk []byte) {
	if len(chunk) > ipc.MaxFileChunk {
		m.log.Debug("dropped oversized host file chunk", "session_id", e.id, "bytes", len(chunk))
		return
	}
	payload := make([]byte, ipc.FileSessionPrefix+len(chunk))
	binary.LittleEndian.PutUint64(payload[:ipc.FileSessionPrefix], e.number)
	copy(payload[ipc.FileSessionPrefix:], chunk)
	m.mu.Lock()
	connected := e.state == Connected
	m.mu.Unlock()
	if !connected {
		return
	}
	if rs, ok := m.sink.(ReliableSink); ok {
		rs.BroadcastReliable(ipc.Host, ipc.File, payload)
		return
	}
	m.sink.Broadcast(ipc.Host, ipc.File, payload)
}

// readHostFile runs the host-side file stream accept loop for the lifetime of
// a connected session. Unexpected streams are closed inside quicx; chunks are
// delivered to the local host until FIN or until the session ends.
func (m *Manager) readHostFile(e *entry, link *quicx.Session) {
	err := link.ServeFileStreams(e.ctx, func(chunk []byte) error {
		m.deliverFile(e, chunk)
		return nil
	})
	if err == nil || e.ctx.Err() != nil || link.Conn.Context().Err() != nil {
		return
	}
	if errors.Is(err, quicx.ErrFileTooLarge) {
		m.log.Warn("host file transfer aborted: exceeds 2 GiB", "session_id", e.id)
		return
	}
	if errors.Is(err, context.Canceled) {
		return
	}
	m.log.Debug("host file stream ended", "session_id", e.id, "error", err)
}
