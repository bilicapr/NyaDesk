package ipc

import (
	"encoding/binary"
	"errors"
	"io"
	"sync"
)

const (
	Control     byte = 1
	Video       byte = 2
	Input       byte = 3
	Clipboard   byte = 4
	MaxFrame         = 16 << 20
	MaxControl       = 64 << 10
	VideoHeader      = 30

	// 30-byte video frame header flags (offset 16, u8) per protocol contract.
	FlagKeyframe       byte = 1 << 0 // 0x01: IDR / keyframe
	FlagConfig         byte = 1 << 1 // 0x02: includes SPS/PPS/VPS
	FlagScreenChanged  byte = 1 << 2 // 0x04: screen geometry or display changed
	FlagCodecMask      byte = 0x18   // bits 3..4: 0=legacy/auto, 1=H.264, 2=HEVC, 3=AV1
	FlagCodecShift          = 3
	FlagColorBT709     byte = 1 << 5 // 0x20: 0=BT.601, 1=BT.709
	FlagColorFullRange byte = 1 << 6 // 0x40: 0=Limited, 1=Full
)

var ErrFrameSize = errors.New("invalid IPC frame length")

// Tiered buffer pool for temporary frame assembly / pooling.
var framePools = [...]struct {
	maxSize int
	pool    sync.Pool
}{
	{maxSize: 4 << 10},
	{maxSize: 16 << 10},
	{maxSize: 64 << 10},
	{maxSize: 256 << 10},
	{maxSize: 1 << 20},
}

// GetBuffer returns a slice with len == n from a tiered sync.Pool when n <= 1 MiB.
func GetBuffer(n int) []byte {
	for i := range framePools {
		if n <= framePools[i].maxSize {
			if p, ok := framePools[i].pool.Get().(*[]byte); ok && cap(*p) >= n {
				return (*p)[:n]
			}
			b := make([]byte, n, framePools[i].maxSize)
			return b
		}
	}
	return make([]byte, n)
}

// PutBuffer returns a buffer previously obtained from GetBuffer back to the pool.
func PutBuffer(b []byte) {
	c := cap(b)
	if c == 0 {
		return
	}
	for i := range framePools {
		if c == framePools[i].maxSize {
			bp := b[:0]
			framePools[i].pool.Put(&bp)
			return
		}
	}
}

func ReadFrame(r io.Reader) (byte, []byte, error) {
	var h [5]byte
	if _, err := io.ReadFull(r, h[:4]); err != nil {
		return 0, nil, err
	}
	n := binary.LittleEndian.Uint32(h[:4])
	if n == 0 || n > MaxFrame {
		return 0, nil, ErrFrameSize
	}
	if _, err := io.ReadFull(r, h[4:5]); err != nil {
		return 0, nil, err
	}
	kind := h[4]
	if !validSize(kind, int(n)-1) {
		return 0, nil, ErrFrameSize
	}
	data := make([]byte, n-1)
	_, err := io.ReadFull(r, data)
	return kind, data, err
}

// ReadFramePooled reads a frame into a pooled buffer. Callers must call PutBuffer(data)
// once the frame is no longer referenced, or copy it out.
func ReadFramePooled(r io.Reader) (byte, []byte, error) {
	var h [5]byte
	if _, err := io.ReadFull(r, h[:4]); err != nil {
		return 0, nil, err
	}
	n := binary.LittleEndian.Uint32(h[:4])
	if n == 0 || n > MaxFrame {
		return 0, nil, ErrFrameSize
	}
	if _, err := io.ReadFull(r, h[4:5]); err != nil {
		return 0, nil, err
	}
	kind := h[4]
	if !validSize(kind, int(n)-1) {
		return 0, nil, ErrFrameSize
	}
	data := GetBuffer(int(n) - 1)
	if _, err := io.ReadFull(r, data); err != nil {
		PutBuffer(data)
		return 0, nil, err
	}
	return kind, data, nil
}

func WriteFrame(w io.Writer, kind byte, p []byte) error {
	if !validSize(kind, len(p)) {
		return ErrFrameSize
	}
	// Coalesce small frames (<= 4 KiB) into a single Write call on stack to halve syscalls.
	if len(p) <= 4096 {
		var stack [5 + 4096]byte
		binary.LittleEndian.PutUint32(stack[:4], uint32(len(p)+1))
		stack[4] = kind
		copy(stack[5:], p)
		return WriteAll(w, stack[:5+len(p)])
	}
	var h [5]byte
	binary.LittleEndian.PutUint32(h[:4], uint32(len(p)+1))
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
