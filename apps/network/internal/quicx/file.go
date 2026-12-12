package quicx

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/ipc"
)

const (
	// MaxFileSize is the hard per-transfer cap from protocol.md §2.6 (2 GiB).
	MaxFileSize uint64 = 2 << 30

	// fileOpenTimeout bounds OpenStreamSync once file_accept has been received.
	fileOpenTimeout = 10 * time.Second
	// fileChunkTimeout bounds a single chunk write; a congested transfer fails
	// instead of blocking the sender forever.
	fileChunkTimeout = 10 * time.Second
)

var (
	// ErrFileUnavailable reports a file operation on a session that lacks the
	// control grant, uses the wrong role, or already has a transfer in flight.
	ErrFileUnavailable = errors.New("QUIC file transfer is not available")
	// ErrFileChunkTooLarge rejects a chunk above the 64 KiB IPC budget.
	ErrFileChunkTooLarge = errors.New("QUIC file chunk is too large")
	// ErrFileTooLarge aborts a transfer that would exceed MaxFileSize.
	ErrFileTooLarge = errors.New("QUIC file exceeds the 2 GiB limit")
	// ErrFileWriteTimeout reports a congested file write. The transfer must be
	// aborted: a partially written stream can never satisfy the peer's sha256.
	ErrFileWriteTimeout = errors.New("QUIC file write timed out")
)

// FileSender is the controller-side handle for one in-flight transfer. It is
// created by OpenFileStream after the host's file_accept, fed by the caller in
// chunks, and finished with CloseWrite (FIN) or Abort (RESET_STREAM).
type FileSender struct {
	session *Session
	stream  *quic.Stream
	max     uint64
	mu      sync.Mutex
	written uint64
	closed  bool
}

// Written reports how many bytes were written to the stream so far.
func (f *FileSender) Written() uint64 {
	if f == nil {
		return 0
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.written
}

// WriteChunk writes one raw file chunk (at most ipc.MaxFileChunk bytes) with a
// bounded write deadline. Any error is terminal for the transfer.
func (f *FileSender) WriteChunk(p []byte) error {
	if f == nil {
		return ErrFileUnavailable
	}
	if len(p) == 0 || len(p) > ipc.MaxFileChunk {
		return ErrFileChunkTooLarge
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.written+uint64(len(p)) > f.max {
		return ErrFileTooLarge
	}
	if f.closed || f.stream == nil {
		return ErrFileUnavailable
	}
	f.stream.SetWriteDeadline(time.Now().Add(fileChunkTimeout))
	if err := ipc.WriteAll(f.stream, p); err != nil {
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return fmt.Errorf("%w: %v", ErrFileWriteTimeout, err)
		}
		return err
	}
	f.written += uint64(len(p))
	return nil
}

// CloseWrite closes the send direction (FIN) and releases the session's file
// slot. The host now verifies size and sha256 and answers with file_done.
func (f *FileSender) CloseWrite() error {
	if f == nil || f.stream == nil {
		return ErrFileUnavailable
	}
	f.mu.Lock()
	if f.closed {
		f.mu.Unlock()
		return nil
	}
	f.closed = true
	f.stream.SetWriteDeadline(time.Now().Add(fileChunkTimeout))
	err := f.stream.Close()
	f.mu.Unlock()
	f.release()
	return err
}

// Abort resets the stream (RESET_STREAM) so the host drops the partial file.
func (f *FileSender) Abort() {
	if f == nil || f.stream == nil {
		return
	}
	f.mu.Lock()
	if f.closed {
		f.mu.Unlock()
		return
	}
	f.closed = true
	f.stream.CancelWrite(0)
	f.mu.Unlock()
	f.release()
}

func (f *FileSender) release() {
	if f == nil || f.session == nil {
		return
	}
	f.session.fileMu.Lock()
	f.session.fileActive = false
	f.session.fileMu.Unlock()
}

// OpenFileStream opens the controller's post-negotiation file stream. It is
// only valid after the peer sent file_accept and only on a control-granted
// session; the stream ID must be the next even, strictly increasing ID so the
// host's ordered accept logic never mistakes it for a media stream.
func (s *Session) OpenFileStream() (*FileSender, error) {
	if s == nil || !s.client || !s.Permission.Control {
		return nil, ErrFileUnavailable
	}
	s.fileMu.Lock()
	if s.fileActive {
		s.fileMu.Unlock()
		return nil, ErrFileUnavailable
	}
	s.fileActive = true
	s.fileMu.Unlock()

	ctx, cancel := context.WithTimeout(s.Conn.Context(), fileOpenTimeout)
	defer cancel()
	stream, err := s.Conn.OpenStreamSync(ctx)
	if err != nil {
		s.fileMu.Lock()
		s.fileActive = false
		s.fileMu.Unlock()
		return nil, err
	}
	s.fileMu.Lock()
	if !nextClientStreamID(s.lastStreamID, stream.StreamID()) {
		s.fileActive = false
		s.fileMu.Unlock()
		stream.CancelWrite(0)
		return nil, ErrAuth
	}
	s.lastStreamID = stream.StreamID()
	s.fileMu.Unlock()
	s.logger().Debug("opened QUIC file stream", "session_id", s.sessionID,
		"stream_id", int64(stream.StreamID()))
	return &FileSender{session: s, stream: stream, max: MaxFileSize}, nil
}

// ExpectFileStream marks this host-side session as waiting for the controller's
// file stream. It is called when the local host forwards file_accept and is
// refused while another stream is still being read.
func (s *Session) ExpectFileStream() error {
	if s == nil || s.client || !s.Permission.Control {
		return ErrFileUnavailable
	}
	s.fileMu.Lock()
	defer s.fileMu.Unlock()
	if s.fileCur != nil {
		return ErrFileUnavailable
	}
	s.fileWant = true
	return nil
}

// FileExpectationPending reports whether a file_accept was forwarded and its
// stream has not arrived yet (diagnostics and tests).
func (s *Session) FileExpectationPending() bool {
	if s == nil {
		return false
	}
	s.fileMu.Lock()
	defer s.fileMu.Unlock()
	return s.fileWant
}

// ClearFileExpectation drops a pending file_accept after file_reject/file_done
// or when the host abandons the transfer.
func (s *Session) ClearFileExpectation() {
	if s == nil {
		return
	}
	s.fileMu.Lock()
	s.fileWant = false
	s.fileMu.Unlock()
}

// AbortFileStream clears the expectation and cancels any stream currently
// being read, so a stalled or cancelled transfer cannot outlive its control
// messages. Reads blocked on the stream return immediately.
func (s *Session) AbortFileStream() {
	if s == nil {
		return
	}
	s.fileMu.Lock()
	s.fileWant = false
	stream := s.fileCur
	s.fileCur = nil
	s.fileMu.Unlock()
	if stream != nil {
		stream.CancelRead(0)
	}
}

// ServeFileStreams is the host-side accept loop for every post-negotiation
// stream. A stream is only read when file_accept is pending; anything else is
// closed as abuse. Each complete chunk is handed to deliver, and a final empty
// chunk signals EOF (FIN). It returns when ctx ends or the connection closes.
//
// Only start it once the negotiated media streams are in place (audio
// available), because this loop owns Conn.AcceptStream from then on.
func (s *Session) ServeFileStreams(ctx context.Context, deliver func([]byte) error) error {
	if s == nil || s.client || !s.Permission.Control {
		return ErrFileUnavailable
	}
	for {
		stream, err := s.Conn.AcceptStream(ctx)
		if err != nil {
			return err
		}
		s.fileMu.Lock()
		expect := s.fileWant && s.fileCur == nil && nextClientStreamID(s.lastStreamID, stream.StreamID())
		if expect {
			s.fileWant = false
			s.fileCur = stream
			s.lastStreamID = stream.StreamID()
		}
		s.fileMu.Unlock()
		if !expect {
			s.logger().Debug("closing unexpected post-negotiation QUIC stream",
				"session_id", s.sessionID, "stream_id", int64(stream.StreamID()))
			stream.CancelRead(0)
			_ = stream.Close()
			continue
		}
		total, readErr := readFileChunks(stream, MaxFileSize, deliver)
		s.fileMu.Lock()
		if s.fileCur == stream {
			s.fileCur = nil
		}
		s.fileMu.Unlock()
		if readErr != nil {
			if ctx.Err() != nil || s.Conn.Context().Err() != nil {
				return readErr
			}
			if errors.Is(readErr, ErrFileTooLarge) {
				stream.CancelRead(0)
			}
			s.logger().Debug("host file stream ended with error",
				"session_id", s.sessionID, "bytes", total, "error", readErr)
			continue
		}
		s.logger().Debug("host file stream complete", "session_id", s.sessionID, "bytes", total)
	}
}

// readFileChunks streams a reader into deliver with a total byte cap. A final
// nil chunk reports the peer's FIN even for an empty file. The delivered slice
// aliases the read buffer and is only valid for the duration of the call.
func readFileChunks(r io.Reader, max uint64, deliver func([]byte) error) (uint64, error) {
	buf := make([]byte, ipc.MaxFileChunk)
	var total uint64
	for {
		n, err := r.Read(buf)
		if n > 0 {
			if total+uint64(n) > max {
				return total, ErrFileTooLarge
			}
			total += uint64(n)
			if derr := deliver(buf[:n]); derr != nil {
				return total, derr
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				if derr := deliver(nil); derr != nil {
					return total, derr
				}
				return total, nil
			}
			return total, err
		}
	}
}
