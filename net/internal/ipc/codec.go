package ipc

import (
	"encoding/binary"
	"errors"
	"io"
)

const (
	Control     byte = 1
	Video       byte = 2
	Input       byte = 3
	MaxFrame         = 16 << 20
	MaxControl       = 64 << 10
	VideoHeader      = 30
)

var ErrFrameSize = errors.New("invalid IPC frame length")

func ReadFrame(r io.Reader) (byte, []byte, error) {
	var h [4]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return 0, nil, err
	}
	n := binary.LittleEndian.Uint32(h[:])
	if n == 0 || n > MaxFrame {
		return 0, nil, ErrFrameSize
	}
	var kind [1]byte
	if _, err := io.ReadFull(r, kind[:]); err != nil {
		return 0, nil, err
	}
	if !validSize(kind[0], int(n)-1) {
		return 0, nil, ErrFrameSize
	}
	data := make([]byte, n-1)
	_, err := io.ReadFull(r, data)
	return kind[0], data, err
}

func WriteFrame(w io.Writer, kind byte, p []byte) error {
	if !validSize(kind, len(p)) {
		return ErrFrameSize
	}
	var h [5]byte
	binary.LittleEndian.PutUint32(h[:], uint32(len(p)+1))
	h[4] = kind
	if err := WriteAll(w, h[:]); err != nil {
		return err
	}
	return WriteAll(w, p)
}

func validSize(kind byte, n int) bool {
	return n < MaxFrame && ((kind != Control && kind != Input) || n <= MaxControl)
}

func WriteAll(w io.Writer, p []byte) error {
	for len(p) != 0 {
		n, err := w.Write(p)
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
		p = p[n:]
	}
	return nil
}
