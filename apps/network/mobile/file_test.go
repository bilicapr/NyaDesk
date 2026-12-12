package mobile

import (
	"io"
	"strings"
	"testing"
	"time"

	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
)

const testFileSHA256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

func startFileTestEngine(t *testing.T) (*Engine, *testRecorder) {
	t.Helper()
	rec := newTestRecorder()
	eng, err := Start(Config{
		DataDir:       t.TempDir(),
		DisableSignal: true,
		LogLevel:      "error",
		LogWriter:     io.Discard,
	}, rec)
	if err != nil {
		t.Fatalf("start engine: %v", err)
	}
	t.Cleanup(eng.Close)
	return eng, rec
}

// TestEngineFileSendValidation pins the SendFileBegin argument checks and that
// an unusable session leaves the state machine idle.
func TestEngineFileSendValidation(t *testing.T) {
	eng, _ := startFileTestEngine(t)
	longID := strings.Repeat("x", 65)
	longName := strings.Repeat("n", 256)

	for _, test := range []struct {
		name       string
		transferID string
		fileName   string
		size       uint64
		sha        string
	}{
		{"empty transfer id", "", "a.txt", 1, testFileSHA256},
		{"transfer id too long", longID, "a.txt", 1, testFileSHA256},
		{"empty name", "t", "", 1, testFileSHA256},
		{"name too long", "t", longName, 1, testFileSHA256},
		{"zero size", "t", "a.txt", 0, testFileSHA256},
		{"over 2 GiB", "t", "a.txt", quicx.MaxFileSize + 1, testFileSHA256},
		{"short sha256", "t", "a.txt", 1, "abc"},
		{"non-hex sha256", "t", "a.txt", 1, strings.Repeat("z", 64)},
	} {
		if eng.SendFileBegin(test.transferID, test.fileName, test.size, test.sha) {
			t.Fatalf("%s: SendFileBegin accepted invalid metadata", test.name)
		}
	}

	// No connected session: a syntactically valid begin still fails cleanly.
	if eng.SendFileBegin("t", "a.txt", 1, testFileSHA256) {
		t.Fatal("SendFileBegin succeeded without an active ui session")
	}
	if eng.SendFileEnd() {
		t.Fatal("SendFileEnd succeeded without a streaming transfer")
	}
	if eng.SendFileCancel() {
		t.Fatal("SendFileCancel succeeded while idle")
	}
	if eng.SendFileChunk([]byte{1}) {
		t.Fatal("SendFileChunk succeeded while idle")
	}
}

// TestEngineFileChunkLimitAbortsTransfer pins the 64 KiB chunk cap and the
// error-recovery path: both reset the state machine to idle.
func TestEngineFileChunkLimitAbortsTransfer(t *testing.T) {
	eng, _ := startFileTestEngine(t)
	eng.setActiveUISession("4242")

	arm := func() {
		t.Helper()
		eng.fileMu.Lock()
		eng.fileState = fileSendStreaming
		eng.fileTransferID = "t-chunk"
		eng.fileSessionID = "4242"
		eng.fileSender = &quicx.FileSender{}
		eng.fileMu.Unlock()
	}
	state := func() fileSendState {
		eng.fileMu.Lock()
		defer eng.fileMu.Unlock()
		return eng.fileState
	}

	arm()
	if eng.SendFileChunk(make([]byte, ipc.MaxFileChunk+1)) {
		t.Fatal("SendFileChunk accepted a chunk above 64 KiB")
	}
	if got := state(); got != fileSendIdle {
		t.Fatalf("state after oversized chunk = %d, want idle", got)
	}

	// A valid chunk on a sender with no stream reports a write failure and
	// still resets, so Kotlin can retry from idle.
	arm()
	if eng.SendFileChunk([]byte("data")) {
		t.Fatal("SendFileChunk succeeded without an open QUIC stream")
	}
	if got := state(); got != fileSendIdle {
		t.Fatalf("state after failed write = %d, want idle", got)
	}

	// Streaming without a sender is also recovered instead of sticking.
	eng.fileMu.Lock()
	eng.fileState = fileSendStreaming
	eng.fileTransferID = "t-nil"
	eng.fileSessionID = "4242"
	eng.fileSender = nil
	eng.fileMu.Unlock()
	if eng.SendFileChunk([]byte("data")) {
		t.Fatal("SendFileChunk succeeded with a nil sender")
	}
	if got := state(); got != fileSendIdle {
		t.Fatalf("state after nil sender = %d, want idle", got)
	}
}

// TestEngineFileAcceptWithoutSessionRecovers pins the file_accept event path
// when the stream cannot be opened: state returns to idle and Kotlin is still
// notified through OnFileEvent (and OnEvent keeps working).
func TestEngineFileAcceptWithoutSessionRecovers(t *testing.T) {
	eng, rec := startFileTestEngine(t)
	eng.setActiveUISession("1")
	eng.fileMu.Lock()
	eng.fileState = fileSendRequested
	eng.fileTransferID = "t-accept"
	eng.fileSessionID = "1"
	eng.fileSize = 10
	eng.fileMu.Unlock()

	eng.Event(RoleUI, "session.control", map[string]any{
		"session_id":  "1",
		"action":      "file_accept",
		"transfer_id": "t-accept",
	})

	eng.fileMu.Lock()
	state := eng.fileState
	eng.fileMu.Unlock()
	if state != fileSendIdle {
		t.Fatalf("state after unopenable file_accept = %d, want idle", state)
	}
	select {
	case ev := <-rec.files:
		if ev.action != "file_accept" || ev.sessionID != 1 {
			t.Fatalf("OnFileEvent = %q session %d, want file_accept session 1", ev.action, ev.sessionID)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for OnFileEvent")
	}
	select {
	case ev := <-rec.events:
		if ev.event != "session.control" {
			t.Fatalf("OnEvent event = %q, want session.control", ev.event)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for the session.control event")
	}
}

// TestEngineFileDoneResetsTransfer pins the terminal control messages: a
// matching file_done returns the state machine to idle and reaches Kotlin.
func TestEngineFileDoneResetsTransfer(t *testing.T) {
	eng, rec := startFileTestEngine(t)
	eng.fileMu.Lock()
	eng.fileState = fileSendFinishing
	eng.fileTransferID = "t-done"
	eng.fileSessionID = "9"
	eng.fileSender = &quicx.FileSender{}
	eng.fileMu.Unlock()

	eng.Event(RoleUI, "session.control", map[string]any{
		"session_id":  "9",
		"action":      "file_done",
		"transfer_id": "t-done",
		"ok":          true,
	})

	eng.fileMu.Lock()
	state := eng.fileState
	eng.fileMu.Unlock()
	if state != fileSendIdle {
		t.Fatalf("state after file_done = %d, want idle", state)
	}
	select {
	case ev := <-rec.files:
		if ev.action != "file_done" {
			t.Fatalf("OnFileEvent action = %q, want file_done", ev.action)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for OnFileEvent(file_done)")
	}
}
