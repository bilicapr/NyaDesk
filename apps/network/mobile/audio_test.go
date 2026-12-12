package mobile

import (
	"bytes"
	"encoding/binary"
	"io"
	"testing"
	"time"

	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
)

// TestEngineOnAudioCallback pins the controller-side mobile path: the session
// manager's media payload (u64 session number + QUIC audio frame) must reach
// OnAudio with the PCM and codec parameters split out.
func TestEngineOnAudioCallback(t *testing.T) {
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
	defer eng.Close()

	pcm := []byte{7, 8, 9, 10, 11, 12}
	frame, err := quicx.EncodeAudioFrame(quicx.AudioFrame{
		Seq: 1, SampleRate: 16000, Channels: 1, Format: ipc.AudioFormatS16LE, PCM: pcm,
	})
	if err != nil {
		t.Fatal(err)
	}
	payload := make([]byte, ipc.AudioSessionPrefix+len(frame))
	binary.LittleEndian.PutUint64(payload[:ipc.AudioSessionPrefix], 4242)
	copy(payload[ipc.AudioSessionPrefix:], frame)

	eng.Broadcast(RoleUI, ipc.Audio, payload)
	select {
	case got := <-rec.audios:
		if got.sessionID != 4242 {
			t.Fatalf("session id = %d, want 4242", got.sessionID)
		}
		if got.sampleRate != 16000 || got.channels != 1 {
			t.Fatalf("format = %d Hz/%d ch, want 16000 Hz/1 ch", got.sampleRate, got.channels)
		}
		if !bytes.Equal(got.pcm, pcm) {
			t.Fatalf("pcm = %x, want %x", got.pcm, pcm)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for the OnAudio callback")
	}

	// Malformed host frames are rejected before they reach the session manager.
	if eng.SendAudioFrame(make([]byte, ipc.AudioFrameOverhead-1)) {
		t.Fatal("SendAudioFrame accepted a frame below the minimum size")
	}
	oversize := make([]byte, ipc.AudioSessionPrefix+4+ipc.MaxAudioFrame+8)
	if eng.SendAudioFrame(oversize) {
		t.Fatal("SendAudioFrame accepted a frame above the 24 KiB cap")
	}
}
