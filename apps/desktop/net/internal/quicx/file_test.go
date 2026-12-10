package quicx

import (
	"bytes"
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"nyadesk/net/internal/ipc"
)

// TestFileStreamTransfer drives the controller file stream after a pending
// file_accept: ordered stream ID, chunked writes, FIN, and an empty EOF chunk.
func TestFileStreamTransfer(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	client, host := authorizeAudioPair(t, ctx, "821", false, Permission{View: true, Control: true})
	if err := host.ExpectFileStream(); err != nil {
		t.Fatalf("ExpectFileStream: %v", err)
	}
	if !host.FileExpectationPending() {
		t.Fatal("file expectation was not armed")
	}
	chunks := make(chan []byte, 64)
	go func() {
		_ = host.ServeFileStreams(ctx, func(chunk []byte) error {
			chunks <- append([]byte(nil), chunk...)
			return nil
		})
	}()

	sender, err := client.OpenFileStream()
	if err != nil {
		t.Fatalf("OpenFileStream: %v", err)
	}
	// control=0, video=4, input=8, audio=12: the file stream is the next even id.
	if got := sender.stream.StreamID(); got != 16 {
		t.Fatalf("file stream id = %d, want 16 (after the fixed media streams)", got)
	}

	data := []byte(strings.Repeat("0123456789", 20000)) // 200 KB, several writes
	for off := 0; off < len(data); off += 30000 {
		end := off + 30000
		if end > len(data) {
			end = len(data)
		}
		if err := sender.WriteChunk(data[off:end]); err != nil {
			t.Fatalf("WriteChunk(%d:%d): %v", off, end, err)
		}
	}
	if err := sender.CloseWrite(); err != nil {
		t.Fatalf("CloseWrite: %v", err)
	}

	var got []byte
	deadline := time.After(10 * time.Second)
	for {
		select {
		case chunk := <-chunks:
			if chunk == nil {
				if !bytes.Equal(got, data) {
					t.Fatalf("received %d bytes, want %d", len(got), len(data))
				}
				if sender.Written() != uint64(len(data)) {
					t.Fatalf("Written() = %d, want %d", sender.Written(), len(data))
				}
				return
			}
			got = append(got, chunk...)
		case <-deadline:
			t.Fatalf("timed out after %d of %d bytes", len(got), len(data))
		}
	}
}

// TestFileStreamRejectsUnexpectedStream pins the anti-abuse rule: without a
// pending file_accept a post-negotiation stream is closed, and the accept loop
// still works for the next legitimate transfer.
func TestFileStreamRejectsUnexpectedStream(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	client, host := authorizeAudioPair(t, ctx, "822", false, Permission{View: true, Control: true})
	chunks := make(chan []byte, 16)
	go func() {
		_ = host.ServeFileStreams(ctx, func(chunk []byte) error {
			chunks <- append([]byte(nil), chunk...)
			return nil
		})
	}()

	rogue, err := client.OpenFileStream()
	if err != nil {
		t.Fatalf("OpenFileStream: %v", err)
	}
	// The host closes the stream; write errors are expected and irrelevant.
	_ = rogue.WriteChunk([]byte("junk"))
	_ = rogue.CloseWrite()
	select {
	case chunk := <-chunks:
		t.Fatalf("unexpected stream data reached the host: %q", chunk)
	case <-time.After(500 * time.Millisecond):
	}

	// A real transfer on the next stream id still works.
	if err := host.ExpectFileStream(); err != nil {
		t.Fatalf("ExpectFileStream: %v", err)
	}
	good, err := client.OpenFileStream()
	if err != nil {
		t.Fatalf("second OpenFileStream: %v", err)
	}
	if err := good.WriteChunk([]byte("ok")); err != nil {
		t.Fatalf("WriteChunk: %v", err)
	}
	if err := good.CloseWrite(); err != nil {
		t.Fatalf("CloseWrite: %v", err)
	}
	var got []byte
	for {
		select {
		case chunk := <-chunks:
			if chunk == nil {
				if !bytes.Equal(got, []byte("ok")) {
					t.Fatalf("received %q, want ok", got)
				}
				return
			}
			got = append(got, chunk...)
		case <-time.After(5 * time.Second):
			t.Fatal("timed out waiting for the legitimate file transfer")
		}
	}
}

// TestFileStreamRequiresControl pins that a view-only controller cannot open
// the file stream at all.
func TestFileStreamRequiresControl(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	client, _ := authorizeAudioPair(t, ctx, "823", true, Permission{View: true, Control: true})
	if client.Permission.Control {
		t.Fatal("view-only client kept control permission")
	}
	if _, err := client.OpenFileStream(); !errors.Is(err, ErrFileUnavailable) {
		t.Fatalf("OpenFileStream on a view-only session = %v, want ErrFileUnavailable", err)
	}
}

func TestFileSenderChunkLimits(t *testing.T) {
	sender := &FileSender{max: MaxFileSize}
	if err := sender.WriteChunk(make([]byte, ipc.MaxFileChunk+1)); !errors.Is(err, ErrFileChunkTooLarge) {
		t.Fatalf("oversized chunk = %v, want ErrFileChunkTooLarge", err)
	}
	if err := sender.WriteChunk(nil); !errors.Is(err, ErrFileChunkTooLarge) {
		t.Fatalf("empty chunk = %v, want ErrFileChunkTooLarge", err)
	}
	capped := &FileSender{max: 8}
	if err := capped.WriteChunk(make([]byte, 9)); !errors.Is(err, ErrFileTooLarge) {
		t.Fatalf("over-cap chunk = %v, want ErrFileTooLarge", err)
	}
	var nilSender *FileSender
	if err := nilSender.WriteChunk([]byte{1}); !errors.Is(err, ErrFileUnavailable) {
		t.Fatalf("nil sender = %v, want ErrFileUnavailable", err)
	}
}

func TestReadFileChunksCapAndEOF(t *testing.T) {
	var delivered [][]byte
	total, err := readFileChunks(strings.NewReader(strings.Repeat("a", ipc.MaxFileChunk)), 100,
		func(chunk []byte) error {
			delivered = append(delivered, append([]byte(nil), chunk...))
			return nil
		})
	if !errors.Is(err, ErrFileTooLarge) {
		t.Fatalf("readFileChunks over cap = %v, want ErrFileTooLarge", err)
	}
	if total != 0 {
		t.Fatalf("total = %d, want 0 (nothing accepted past the cap)", total)
	}

	delivered = nil
	total, err = readFileChunks(strings.NewReader(""), MaxFileSize, func(chunk []byte) error {
		delivered = append(delivered, chunk)
		return nil
	})
	if err != nil || total != 0 {
		t.Fatalf("empty file = %d, %v; want 0, nil", total, err)
	}
	if len(delivered) != 1 || delivered[0] != nil {
		t.Fatalf("empty file deliveries = %v, want one nil EOF marker", delivered)
	}
}
