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
