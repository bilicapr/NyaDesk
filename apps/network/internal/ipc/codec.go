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
	Clipboard   byte = 4
	Audio       byte = 5
	File        byte = 6
	MaxFrame         = 16 << 20
	MaxControl       = 64 << 10
	VideoHeader      = 30

	// File frame constants (protocol.md §2.6). One file frame on the media IPC
	// connection is a u64 session number followed by a raw file chunk. An empty
	// chunk (payload length == FileSessionPrefix) marks end-of-file for that
	// session's in-flight transfer.
	FileSessionPrefix = 8
	MaxFileChunk      = 64 << 10

	// Audio frame constants (protocol.md §2.4). One audio frame on the media
	// IPC connection is a u64 session number followed by the QUIC audio frame
	// (u32 LE length + 16-byte header + PCM).
	AudioSessionPrefix = 8
	AudioHeader        = 16
	MaxAudioFrame      = 24 << 10
	AudioFormatS16LE   = 0

	// AudioFrameOverhead is the smallest valid media IPC audio payload:
	// session number + length prefix + frame header, with an empty PCM payload.
	AudioFrameOverhead = AudioSessionPrefix + 4 + AudioHeader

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

// readHeader validates the declared frame length without allocating the payload.
func readHeader(r io.Reader) (byte, int, error) {
	var h [5]byte
	if _, err := io.ReadFull(r, h[:4]); err != nil {
		return 0, 0, err
	}
	n := binary.LittleEndian.Uint32(h[:4])
	if n == 0 || n > MaxFrame {
		return 0, 0, ErrFrameSize
	}
	if _, err := io.ReadFull(r, h[4:]); err != nil {
		return 0, 0, err
	}
	kind, size := h[4], int(n)-1
	if !validSize(kind, size) {
		return 0, 0, ErrFrameSize
	}
	return kind, size, nil
}

func ReadFrame(r io.Reader) (byte, []byte, error) {
	kind, size, err := readHeader(r)
	if err != nil {
		return 0, nil, err
	}
	data := make([]byte, size)
	_, err = io.ReadFull(r, data)
	return kind, data, err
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
	if n < 0 || n >= MaxFrame {
		return false
	}
	switch kind {
	case Control, Input:
		return n <= MaxControl
	case Audio:
		return n <= AudioSessionPrefix+4+MaxAudioFrame
	case File:
		return n >= FileSessionPrefix && n <= FileSessionPrefix+MaxFileChunk
	default:
		return true
	}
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
