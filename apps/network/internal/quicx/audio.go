package quicx

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"time"

	"nyadesk/net/internal/ipc"
)

var (
	// ErrAudioUnavailable reports an audio operation on a session that did not
	// negotiate the "audio" capability (or uses the wrong role for it).
	ErrAudioUnavailable = errors.New("QUIC audio stream is not available")
	// ErrAudioWriteTimeout reports a congested audio stream. Audio is view-level:
	// callers should drop frames instead of tearing the session down.
	ErrAudioWriteTimeout = errors.New("QUIC audio write timed out")
)

// AudioFrame is one protocol.md §2.4 audio frame. PCM aliases the source
// buffer, which is only valid until the caller mutates or releases it.
type AudioFrame struct {
	Seq        uint64
	SampleRate uint32
	Channels   uint16
	Format     byte
	PCM        []byte
}

// DecodeAudioFrame parses a length-prefixed QUIC audio frame. Length prefixes,
// the frame size cap and the fixed header fields are validated so a malformed
// peer frame can never be parsed as PCM.
func DecodeAudioFrame(frame []byte) (AudioFrame, error) {
	var f AudioFrame
	if len(frame) < 4+ipc.AudioHeader {
		return f, ipc.ErrFrameSize
	}
	n := binary.LittleEndian.Uint32(frame[:4])
	if n < ipc.AudioHeader || n > ipc.MaxAudioFrame || uint64(n)+4 != uint64(len(frame)) {
		return f, ipc.ErrFrameSize
	}
	body := frame[4:]
	f.Seq = binary.LittleEndian.Uint64(body[0:8])
	f.SampleRate = binary.LittleEndian.Uint32(body[8:12])
	f.Channels = binary.LittleEndian.Uint16(body[12:14])
	f.Format = body[14]
	if body[15] != 0 || f.SampleRate == 0 || f.Channels == 0 {
		return f, ipc.ErrFrameSize
	}
	f.PCM = body[ipc.AudioHeader:]
	return f, nil
}

// EncodeAudioFrame builds a length-prefixed QUIC audio frame. The first format
// is 16 kHz mono s16le; other formats are rejected until the decoder grows.
func EncodeAudioFrame(f AudioFrame) ([]byte, error) {
	if f.SampleRate == 0 || f.Channels == 0 || f.Format != ipc.AudioFormatS16LE {
		return nil, ipc.ErrFrameSize
	}
	n := ipc.AudioHeader + len(f.PCM)
	if n > ipc.MaxAudioFrame {
		return nil, ipc.ErrFrameSize
	}
	frame := make([]byte, 4+n)
	binary.LittleEndian.PutUint32(frame[:4], uint32(n))
	binary.LittleEndian.PutUint64(frame[4:12], f.Seq)
	binary.LittleEndian.PutUint32(frame[12:16], f.SampleRate)
	binary.LittleEndian.PutUint16(frame[16:18], f.Channels)
	frame[18] = f.Format
	frame[19] = 0 // reserved
	copy(frame[20:], f.PCM)
	return frame, nil
}

// WriteAudio writes one length-prefixed audio frame on the host side of the
// QUIC audio stream. The stream carries raw binary; a timeout is reported as
// ErrAudioWriteTimeout so callers can drop audio without killing the session.
func (s *Session) WriteAudio(frame []byte) error {
	if s == nil || s.client || s.audio == nil {
		return ErrAudioUnavailable
	}
	f, err := DecodeAudioFrame(frame)
	if err != nil {
		return err
	}
	if f.Format != ipc.AudioFormatS16LE {
		return ipc.ErrFrameSize
	}
	s.audio.SetWriteDeadline(time.Now().Add(streamTimeout))
	if err := ipc.WriteAll(s.audio, frame); err != nil {
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return fmt.Errorf("%w: %v", ErrAudioWriteTimeout, err)
		}
		return err
	}
	return nil
}

// ReadAudio reads length-prefixed audio frames on the controller side and
// hands each complete frame (length prefix included) to deliver. It returns
// when the stream ends or a malformed frame is seen; audio failures are not
// session failures.
func (s *Session) ReadAudio(deliver func([]byte)) error {
	if s == nil || !s.client || s.audio == nil {
		return ErrAudioUnavailable
	}
	r := bufio.NewReaderSize(s.audio, 64*1024)
	var header [4]byte
	for {
		if _, err := io.ReadFull(r, header[:]); err != nil {
			return err
		}
		n := binary.LittleEndian.Uint32(header[:])
		if n < ipc.AudioHeader || n > ipc.MaxAudioFrame {
			return ipc.ErrFrameSize
		}
		frame := make([]byte, 4+int(n))
		copy(frame[:4], header[:])
		if _, err := io.ReadFull(r, frame[4:]); err != nil {
			return err
		}
		if _, err := DecodeAudioFrame(frame); err != nil {
			return err
		}
		deliver(frame)
	}
}
