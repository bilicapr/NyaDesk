package ipc

import (
	"bufio"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"sync"
	"testing"
	"time"
)

type audioRecord struct {
	role string
	kind byte
	data []byte
}

type audioTestHandler struct {
	mu     sync.Mutex
	frames []audioRecord
}

func (h *audioTestHandler) Call(context.Context, string, Request) (any, *Fault) {
	return map[string]any{"ok": true}, nil
}

func (h *audioTestHandler) Frame(role string, kind byte, data []byte) {
	h.mu.Lock()
	h.frames = append(h.frames, audioRecord{role: role, kind: kind, data: append([]byte(nil), data...)})
	h.mu.Unlock()
}

func (h *audioTestHandler) Disconnected(string) {}

func (h *audioTestHandler) audioFrames() []audioRecord {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]audioRecord(nil), h.frames...)
}

func testMediaAudioPayload(session uint64) []byte {
	pcm := []byte{1, 2, 3, 4}
	payload := make([]byte, AudioSessionPrefix+4+AudioHeader+len(pcm))
	binary.LittleEndian.PutUint64(payload[:8], session)
	binary.LittleEndian.PutUint32(payload[8:12], uint32(AudioHeader+len(pcm)))
	binary.LittleEndian.PutUint64(payload[12:20], 42)
	binary.LittleEndian.PutUint32(payload[20:24], 16000)
	binary.LittleEndian.PutUint16(payload[24:26], 1)
	payload[26] = AudioFormatS16LE
	copy(payload[28:], pcm)
	return payload
}

// TestIPCMediaAudioAccepted pins the media routing rule: a host media peer may
// send audio frames, but the same frame on a control pipe is rejected without
// desynchronizing the pipe.
func TestIPCMediaAudioAccepted(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	profile := fmt.Sprintf("test-media-audio-%d", os.Getpid())
	h := &audioTestHandler{}
	srv, err := Start(ctx, profile, h)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	// A host control peer must be attached for media frames to be accepted.
	hostR, hostConn := dialTestPeer(t, ctx, profile, Host, false)
	_, mediaConn := dialTestPeer(t, ctx, profile, Host, true)

	payload := testMediaAudioPayload(0x1122334455667788)
	if err := WriteFrame(mediaConn, Audio, payload); err != nil {
		t.Fatalf("send media audio frame: %v", err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		frames := h.audioFrames()
		if len(frames) > 0 {
			if frames[0].kind != Audio || string(frames[0].data) != string(payload) {
				t.Fatalf("routed frame = kind %d data %x, want kind %d data %x",
					frames[0].kind, frames[0].data, Audio, payload)
			}
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if frames := h.audioFrames(); len(frames) == 0 {
		t.Fatal("host media audio frame was not delivered to the handler")
	}

	// Audio on the host control pipe is disallowed but must be consumed cleanly.
	if err := WriteFrame(hostConn, Audio, payload); err != nil {
		t.Fatalf("send control-pipe audio: %v", err)
	}
	req := []byte(`{"id":"after-audio","method":"device.info","params":{}}`)
	if err := WriteFrame(hostConn, Control, req); err != nil {
		t.Fatalf("send control after audio: %v", err)
	}
	_ = hostConn.(net.Conn).SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		kind, data, err := ReadFrame(hostR)
		if err != nil {
			t.Fatalf("control pipe broke after rejected audio frame: %v", err)
		}
		if kind != Control {
			continue
		}
		var resp Response
		if err := json.Unmarshal(data, &resp); err != nil {
			t.Fatalf("bad control response: %v", err)
		}
		if resp.ID == "after-audio" {
			break
		}
	}
	if frames := h.audioFrames(); len(frames) != 1 {
		t.Fatalf("handler audio frames = %d, want 1 (control pipe audio must be dropped)", len(frames))
	}
}

// TestIPCAudioBroadcastToMediaPeer pins the controller-side rule: audio is
// broadcast on media pipes only, mirroring video.
func TestIPCAudioBroadcastToMediaPeer(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	profile := fmt.Sprintf("test-audio-bcast-%d", os.Getpid())
	h := &audioTestHandler{}
	srv, err := Start(ctx, profile, h)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	_, _ = dialTestPeer(t, ctx, profile, UI, false)
	mediaR, mediaConn := dialTestPeer(t, ctx, profile, UI, true)
	_ = mediaConn.(net.Conn).SetReadDeadline(time.Now().Add(3 * time.Second))

	payload := testMediaAudioPayload(99)
	srv.Broadcast(UI, Audio, payload)

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		kind, data, err := ReadFrame(mediaR)
		if err != nil {
			t.Fatalf("read broadcast audio: %v", err)
		}
		if kind == Audio {
			if string(data) != string(payload) {
				t.Fatalf("broadcast payload = %x, want %x", data, payload)
			}
			return
		}
	}
	t.Fatal("timed out waiting for broadcast audio frame")
}

// TestIPCAudioFrameSizeCapped pins the 24 KiB audio cap at the IPC boundary.
func TestIPCAudioFrameSizeCapped(t *testing.T) {
	payload := make([]byte, AudioSessionPrefix+4+MaxAudioFrame+1)
	if err := WriteFrame(bufio.NewWriter(&discardWriter{}), Audio, payload); err == nil {
		t.Fatal("WriteFrame accepted an audio payload above the 24 KiB cap")
	}
}

type discardWriter struct{}

func (discardWriter) Write(p []byte) (int, error) { return len(p), nil }
