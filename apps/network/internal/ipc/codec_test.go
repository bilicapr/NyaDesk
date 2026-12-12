package ipc

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"testing"
)

// oneByteReader deliberately splits both headers and payloads.
type oneByteReader struct{ io.Reader }

func (r oneByteReader) Read(p []byte) (int, error) {
	if len(p) > 1 {
		p = p[:1]
	}
	return r.Reader.Read(p)
}

func TestCodecFragmentedAndCoalesced(t *testing.T) {
	var buf bytes.Buffer
	message := []byte(`{"id":"1","method":"hello"}`)
	if err := WriteFrame(&buf, Control, message); err != nil {
		t.Fatal(err)
	}
	if err := WriteFrame(&buf, Video, []byte{0, 1, 2, 3}); err != nil {
		t.Fatal(err)
	}
	if n := binary.LittleEndian.Uint32(buf.Bytes()); n != uint32(len(message)+1) {
		t.Fatalf("wire length = %d", n)
	}
	r := oneByteReader{&buf}
	for _, want := range []struct {
		kind byte
		data []byte
	}{{Control, message}, {Video, []byte{0, 1, 2, 3}}} {
		kind, data, err := ReadFrame(r)
		if err != nil || kind != want.kind || !bytes.Equal(data, want.data) {
			t.Fatalf("ReadFrame = %d, %q, %v", kind, data, err)
		}
	}
	if _, _, err := ReadFrame(r); err != io.EOF {
		t.Fatalf("end of input: %v", err)
	}
}

func TestCodecRejectsMalformedLengths(t *testing.T) {
	for _, test := range []struct {
		name string
		n    uint32
		kind byte
		err  error
	}{
		{"zero", 0, Video, ErrFrameSize},
		{"over 16 MiB", MaxFrame + 1, Video, ErrFrameSize},
		{"control over 64 KiB", MaxControl + 2, Control, ErrFrameSize},
		{"input over 64 KiB", MaxControl + 2, Input, ErrFrameSize},
		{"truncated payload", 3, Video, io.ErrUnexpectedEOF},
	} {
		t.Run(test.name, func(t *testing.T) {
			var h [6]byte
			binary.LittleEndian.PutUint32(h[:], test.n)
			h[4], h[5] = test.kind, 42
			if _, _, err := ReadFrame(bytes.NewReader(h[:])); !errors.Is(err, test.err) {
				t.Fatalf("got %v, want %v", err, test.err)
			}
		})
	}
	if _, _, err := ReadFrame(bytes.NewReader([]byte{2, 0})); err != io.ErrUnexpectedEOF {
		t.Fatalf("truncated header: %v", err)
	}
	if err := WriteFrame(io.Discard, Control, make([]byte, MaxControl+1)); !errors.Is(err, ErrFrameSize) {
		t.Fatalf("oversized write: %v", err)
	}
}

// TestFileFrameSizeValidation pins the kind 6 contract: a file payload is the
// u64 session number plus 0..64 KiB of data, so 8 bytes is the EOF marker and
// anything below or above the window is rejected.
func TestFileFrameSizeValidation(t *testing.T) {
	var buf bytes.Buffer
	eof := make([]byte, FileSessionPrefix)
	if err := WriteFrame(&buf, File, eof); err != nil {
		t.Fatalf("WriteFrame(EOF): %v", err)
	}
	full := make([]byte, FileSessionPrefix+MaxFileChunk)
	if err := WriteFrame(&buf, File, full); err != nil {
		t.Fatalf("WriteFrame(full chunk): %v", err)
	}
	if err := WriteFrame(io.Discard, File, make([]byte, FileSessionPrefix-1)); !errors.Is(err, ErrFrameSize) {
		t.Fatalf("below session prefix = %v, want ErrFrameSize", err)
	}
	if err := WriteFrame(io.Discard, File, make([]byte, FileSessionPrefix+MaxFileChunk+1)); !errors.Is(err, ErrFrameSize) {
		t.Fatalf("above chunk cap = %v, want ErrFrameSize", err)
	}

	for _, want := range [][]byte{eof, full} {
		kind, data, err := ReadFrame(&buf)
		if err != nil || kind != File || !bytes.Equal(data, want) {
			t.Fatalf("ReadFrame = %d, %d bytes, %v; want File, %d bytes", kind, len(data), err, len(want))
		}
	}

	// The read side applies the same window to a peer-declared length.
	var h [6]byte
	binary.LittleEndian.PutUint32(h[:], uint32(1+FileSessionPrefix-1))
	h[4] = File
	if _, _, err := ReadFrame(bytes.NewReader(h[:])); !errors.Is(err, ErrFrameSize) {
		t.Fatalf("short file frame on read = %v, want ErrFrameSize", err)
	}
}
