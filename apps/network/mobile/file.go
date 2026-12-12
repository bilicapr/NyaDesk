package mobile

import (
	"encoding/json"
	"errors"
	"strconv"
	"strings"

	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
)

// fileSendState is the controller-side file transfer state machine. At most
// one transfer may exist at a time; every terminal path returns to idle.
type fileSendState int

const (
	fileSendIdle fileSendState = iota
	fileSendRequested
	fileSendStreaming
	fileSendFinishing
)

// fileEvent is one protocol.md §2.6 control message delivered to OnFileEvent.
type fileEvent struct {
	sessionID uint64
	action    string
	payload   []byte
}

var fileActions = map[string]struct{}{
	"file_send":   {},
	"file_accept": {},
	"file_reject": {},
	"file_cancel": {},
	"file_done":   {},
}

func isFileActionName(action string) bool {
	_, ok := fileActions[action]
	return ok
}

// handleSessionEvent tracks the controller's file state and the currently
// usable ui session. It runs before the event is queued for OnEvent.
func (e *Engine) handleSessionEvent(role, name string, data any, raw []byte) {
	if role != RoleUI {
		return
	}
	switch name {
	case "session.control":
		if payload, ok := data.(map[string]any); ok {
			if action, _ := payload["action"].(string); strings.EqualFold(strings.TrimSpace(action), "control_revoked") {
				// The host took control back: an in-flight transfer is no longer
				// permitted, so abort locally without echoing file_cancel.
				e.abortActiveFileTransfer(false)
			}
			e.handleFileControl(payload, raw)
		}
	case "session.state":
		var st struct {
			SessionID string `json:"session_id"`
			State     string `json:"state"`
		}
		if json.Unmarshal(raw, &st) == nil && (st.State == "closed" || st.State == "failed") {
			e.sessionEnded(st.SessionID)
		}
	}
}

func (e *Engine) setActiveUISession(id string) {
	e.fileMu.Lock()
	e.activeUISession = id
	e.fileMu.Unlock()
}

// sessionEnded aborts any transfer bound to a session that closed.
func (e *Engine) sessionEnded(id string) {
	e.fileMu.Lock()
	var sender *quicx.FileSender
	if e.fileSessionID == id {
		sender = e.fileSender
		e.resetFileLocked()
	}
	if e.activeUISession == id {
		e.activeUISession = ""
	}
	e.fileMu.Unlock()
	if sender != nil {
		sender.Abort()
	}
}

// handleFileControl advances the state machine on peer file_* messages and
// forwards them to Kotlin through the file event dispatcher.
func (e *Engine) handleFileControl(payload map[string]any, raw []byte) {
	action, _ := payload["action"].(string)
	action = strings.ToLower(strings.TrimSpace(action))
	if !isFileActionName(action) {
		return
	}
	transferID, _ := payload["transfer_id"].(string)
	var sessionID uint64
	if s, ok := payload["session_id"].(string); ok {
		sessionID, _ = strconv.ParseUint(s, 10, 64)
	}
	switch action {
	case "file_accept":
		e.acceptFileStream(transferID)
	case "file_reject", "file_done", "file_cancel":
		e.finishFileTransfer(transferID)
	}
	select {
	case e.fileOut <- fileEvent{sessionID: sessionID, action: action, payload: raw}:
	case <-e.ctx.Done():
	default:
		e.log.Warn("mobile file event queue full; dropping file event", "action", action)
	}
}

// acceptFileStream opens the QUIC file stream as soon as file_accept arrives
// and only then reports Streaming, so SendFileChunk from the callback can
// never race the stream setup.
func (e *Engine) acceptFileStream(transferID string) {
	e.fileMu.Lock()
	if e.fileState != fileSendRequested || e.fileTransferID != transferID || e.fileSessionID == "" {
		e.fileMu.Unlock()
		e.log.Debug("stale file_accept ignored", "transfer_id", transferID)
		return
	}
	sessionID := e.fileSessionID
	e.fileMu.Unlock()

	sm := e.sessions.Load()
	if sm == nil {
		e.abortFileSend(sessionID, transferID, true)
		return
	}
	sender, err := sm.OpenFileStream(sessionID)
	if err != nil {
		e.log.Debug("file_accept could not open QUIC file stream",
			"session_id", sessionID, "error", err)
		e.abortFileSend(sessionID, transferID, true)
		return
	}
	e.fileMu.Lock()
	if e.fileState != fileSendRequested || e.fileTransferID != transferID || e.fileSessionID != sessionID {
		e.fileMu.Unlock()
		sender.Abort()
		return
	}
	e.fileSender = sender
	e.fileState = fileSendStreaming
	e.fileMu.Unlock()
	e.log.Debug("mobile file transfer streaming", "session_id", sessionID, "transfer_id", transferID)
}

// finishFileTransfer releases the state machine after file_done / file_reject
// / file_cancel. transferID "" is accepted only to reset a stuck state.
func (e *Engine) finishFileTransfer(transferID string) {
	e.fileMu.Lock()
	if e.fileTransferID != "" && transferID != "" && e.fileTransferID != transferID {
		e.fileMu.Unlock()
		return
	}
	sender := e.fileSender
	e.resetFileLocked()
	e.fileMu.Unlock()
	if sender != nil {
		sender.Abort()
	}
}

func (e *Engine) resetFileLocked() {
	e.fileState = fileSendIdle
	e.fileTransferID = ""
	e.fileSessionID = ""
	e.fileSize = 0
	e.fileSender = nil
}

func (e *Engine) abortActiveFileTransfer(notifyPeer bool) {
	e.fileMu.Lock()
	sessionID, transferID := e.fileSessionID, e.fileTransferID
	active := e.fileState != fileSendIdle
	e.fileMu.Unlock()
	if active {
		e.abortFileSend(sessionID, transferID, notifyPeer)
	}
}

func (e *Engine) abortFileSend(sessionID, transferID string, notifyPeer bool) {
	e.fileMu.Lock()
	if transferID != "" && e.fileTransferID != transferID {
		e.fileMu.Unlock()
		return
	}
	sender := e.fileSender
	e.resetFileLocked()
	e.fileMu.Unlock()
	if sender != nil {
		sender.Abort()
	}
	if notifyPeer && sessionID != "" {
		if err := e.sendFileControl(sessionID, map[string]any{
			"session_id":  sessionID,
			"action":      "file_cancel",
			"transfer_id": transferID,
		}); err != nil {
			e.log.Debug("file_cancel control failed", "session_id", sessionID, "error", err)
		}
	}
}

func (e *Engine) sendFileControl(sessionID string, payload map[string]any) error {
	sm := e.sessions.Load()
	if sm == nil {
		return errors.New("engine is stopping")
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	return sm.SendControl(RoleUI, sessionID, raw)
}

// SendFileBegin starts a controller-side transfer: validates the file
// metadata, then sends session.control action=file_send over the active ui
// session. It returns false when another transfer is active or no connected
// controller session exists.
func (e *Engine) SendFileBegin(transferID, name string, size uint64, sha256Hex string) bool {
	if e == nil || e.ctx.Err() != nil {
		return false
	}
	transferID = strings.TrimSpace(transferID)
	name = strings.TrimSpace(name)
	if transferID == "" || len(transferID) > 64 || name == "" || len(name) > 255 ||
		size == 0 || size > quicx.MaxFileSize || !validSHA256Hex(sha256Hex) {
		return false
	}
	e.fileMu.Lock()
	if e.fileState != fileSendIdle || e.activeUISession == "" {
		e.fileMu.Unlock()
		return false
	}
	sessionID := e.activeUISession
	e.fileState = fileSendRequested
	e.fileTransferID = transferID
	e.fileSessionID = sessionID
	e.fileSize = size
	e.fileSender = nil
	e.fileMu.Unlock()
	err := e.sendFileControl(sessionID, map[string]any{
		"session_id":  sessionID,
		"action":      "file_send",
		"transfer_id": transferID,
		"name":        name,
		"size":        size,
		"sha256":      strings.ToLower(sha256Hex),
	})
	if err != nil {
		e.fileMu.Lock()
		if e.fileState == fileSendRequested && e.fileTransferID == transferID {
			e.resetFileLocked()
		}
		e.fileMu.Unlock()
		e.log.Debug("file_send control failed", "session_id", sessionID, "error", err)
		return false
	}
	e.log.Debug("mobile file transfer requested", "session_id", sessionID,
		"transfer_id", transferID, "bytes", size)
	return true
}

// SendFileChunk writes one chunk (at most 64 KiB) to the open QUIC file
// stream. A rejected or failed chunk aborts the whole transfer and notifies
// the peer with file_cancel, so the state machine never gets stuck.
func (e *Engine) SendFileChunk(data []byte) bool {
	if e == nil {
		return false
	}
	e.fileMu.Lock()
	state, sender := e.fileState, e.fileSender
	sessionID, transferID := e.fileSessionID, e.fileTransferID
	e.fileMu.Unlock()
	if state != fileSendStreaming || sender == nil {
		if state == fileSendStreaming {
			// Streaming without a stream is an inconsistent state (for example
			// after a lost accept); abort so a retry can start from idle.
			e.abortFileSend(sessionID, transferID, true)
		}
		return false
	}
	if len(data) == 0 || len(data) > ipc.MaxFileChunk {
		e.log.Debug("mobile file chunk rejected", "bytes", len(data), "limit", ipc.MaxFileChunk)
		e.abortFileSend(sessionID, transferID, true)
		return false
	}
	if err := sender.WriteChunk(data); err != nil {
		e.log.Debug("mobile file chunk write failed", "error", err)
		e.abortFileSend(sessionID, transferID, true)
		return false
	}
	return true
}

// SendFileEnd closes the send direction (FIN) and waits for the host's
// file_done, which is reported through OnFileEvent.
func (e *Engine) SendFileEnd() bool {
	if e == nil {
		return false
	}
	e.fileMu.Lock()
	if e.fileState != fileSendStreaming || e.fileSender == nil {
		e.fileMu.Unlock()
		return false
	}
	sender := e.fileSender
	sessionID, transferID := e.fileSessionID, e.fileTransferID
	e.fileState = fileSendFinishing
	e.fileMu.Unlock()
	if err := sender.CloseWrite(); err != nil {
		e.log.Debug("file send FIN failed", "error", err)
		e.abortFileSend(sessionID, transferID, true)
		return false
	}
	return true
}

// SendFileCancel aborts the active transfer (if any) and tells the peer with
// session.control action=file_cancel.
func (e *Engine) SendFileCancel() bool {
	if e == nil {
		return false
	}
	e.fileMu.Lock()
	if e.fileState == fileSendIdle {
		e.fileMu.Unlock()
		return false
	}
	sessionID, transferID := e.fileSessionID, e.fileTransferID
	sender := e.fileSender
	e.resetFileLocked()
	e.fileMu.Unlock()
	if sender != nil {
		sender.Abort()
	}
	if sessionID != "" {
		if err := e.sendFileControl(sessionID, map[string]any{
			"session_id":  sessionID,
			"action":      "file_cancel",
			"transfer_id": transferID,
		}); err != nil {
			e.log.Debug("file_cancel control failed", "session_id", sessionID, "error", err)
		}
	}
	return true
}

func validSHA256Hex(s string) bool {
	if len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') && (c < 'A' || c > 'F') {
			return false
		}
	}
	return true
}

func (e *Engine) fileDispatchLoop() {
	defer e.bgWG.Done()
	for {
		select {
		case <-e.ctx.Done():
			return
		case ev := <-e.fileOut:
			if e.ctx.Err() != nil {
				return
			}
			e.invokeCallback(func() { e.cb.OnFileEvent(ev.sessionID, ev.action, ev.payload) })
		}
	}
}
