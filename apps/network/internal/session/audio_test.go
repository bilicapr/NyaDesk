package session

import (
	"bytes"
	"context"
	"encoding/binary"
	"testing"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
)

func testAudioFrame(t *testing.T, seq uint64) []byte {
	t.Helper()
	frame, err := quicx.EncodeAudioFrame(quicx.AudioFrame{
		Seq: seq, SampleRate: 16000, Channels: 1, PCM: []byte{1, 2, 3, 4, 5, 6},
	})
	if err != nil {
		t.Fatalf("EncodeAudioFrame: %v", err)
	}
	return frame
}

func testAudioMediaPayload(sessionNumber uint64, frame []byte) []byte {
	payload := make([]byte, ipc.AudioSessionPrefix+len(frame))
	binary.LittleEndian.PutUint64(payload[:ipc.AudioSessionPrefix], sessionNumber)
	copy(payload[ipc.AudioSessionPrefix:], frame)
	return payload
}

// TestAudioQueueOverflowDropsWithoutBlocking pins the lossy audio queue: a full
// queue drops whole frames (counted) instead of waiting, so audio can never
// stall the video or input paths.
func TestAudioQueueOverflowDropsWithoutBlocking(t *testing.T) {
	hostID, _ := newTestIdentities(t)
	m := New(t.Context(), punch.Sockets{}, nil, hostID, &fakeSink{}, newDiscardLogger(), "")
	defer m.Close()

	e := &entry{id: "901", number: 901, role: ipc.Host}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	frame := testAudioFrame(t, 1)

	start := time.Now()
	for i := 0; i < 64; i++ {
		m.enqueueHostAudio(e, frame)
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("enqueueing 64 frames took %v; audio enqueue must never block", elapsed)
	}
	if got := len(e.audio); got != audioQueueCap {
		t.Fatalf("audio queue len = %d, want %d", got, audioQueueCap)
	}
	wantDropped := uint64(64 - audioQueueCap)
	if got := e.audioDropped.Load(); got != wantDropped {
		t.Fatalf("audioDropped = %d, want %d", got, wantDropped)
	}

	// Malformed frames (length mismatch / too short) are rejected and counted.
	m.enqueueHostAudio(e, []byte{1, 2, 3})
	m.enqueueHostAudio(e, append([]byte{}, frame[:len(frame)-1]...))
	if got := e.audioDropped.Load(); got != wantDropped+2 {
		t.Fatalf("audioDropped after malformed frames = %d, want %d", got, wantDropped+2)
	}

	// Once audio is disabled for the session, frames are dropped immediately.
	for len(e.audio) > 0 {
		<-e.audio
	}
	e.audioOff.Store(true)
	m.enqueueHostAudio(e, frame)
	if got := len(e.audio); got != 0 {
		t.Fatalf("audio queued after audioOff: len = %d", got)
	}
	if got := e.audioDropped.Load(); got != wantDropped+3 {
		t.Fatalf("audioDropped after audioOff = %d, want %d", got, wantDropped+3)
	}
}

// TestHostAudioFrameRoutesBySessionNumber drives forward.go's Frame routing:
// the media payload's u64 session number selects the session and is stripped
// before the frame enters that session's audio queue.
func TestHostAudioFrameRoutesBySessionNumber(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	_, hostSess, hostID := newControlPayloadPair(t, ctx, false)
	sink := &fakeSink{}
	m := New(ctx, punch.Sockets{}, nil, hostID, sink, newDiscardLogger(), "")
	defer m.Close()

	e := &entry{id: "913", number: 913, role: ipc.Host}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected
	e.link = hostSess
	if !hostSess.AudioAvailable() {
		t.Fatal("test link did not negotiate audio")
	}

	frame := testAudioFrame(t, 5)
	m.Frame(ipc.Host, ipc.Audio, testAudioMediaPayload(913, frame))
	select {
	case got := <-e.audio:
		if !bytes.Equal(got, frame) {
			t.Fatalf("queued frame = %x, want %x (session prefix stripped)", got, frame)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("audio frame was not queued for the matching session")
	}

	// A payload for an unknown session number must be ignored.
	m.Frame(ipc.Host, ipc.Audio, testAudioMediaPayload(914, frame))
	select {
	case got := <-e.audio:
		t.Fatalf("frame for another session was queued: %x", got)
	default:
	}
}

// TestDeliverAudioPrefixesSessionNumber pins the controller-side forwarding
// format: u64 LE session number + the QUIC audio frame.
func TestDeliverAudioPrefixesSessionNumber(t *testing.T) {
	uiID, _ := newTestIdentities(t)
	sink := &fakeSink{}
	m := New(t.Context(), punch.Sockets{}, nil, uiID, sink, newDiscardLogger(), "")
	defer m.Close()

	e := &entry{id: "914", number: 0x0102030405060708, role: ipc.UI}
	if err := m.add(e); err != nil {
		t.Fatal(err)
	}
	e.state = Connected

	frame := testAudioFrame(t, 9)
	m.deliverAudio(e, frame)
	frames := sink.findFrames(ipc.UI, ipc.Audio)
	if len(frames) != 1 {
		t.Fatalf("broadcast audio frames = %d, want 1", len(frames))
	}
	want := testAudioMediaPayload(e.number, frame)
	if !bytes.Equal(frames[0].data, want) {
		t.Fatalf("broadcast payload = %x, want %x", frames[0].data, want)
	}
}

// TestAudioWorkersForwardBothDirections wires the real per-session audio
// workers: host Frame() -> audio queue -> QUIC stream -> controller ReadAudio
// -> media broadcast with the session prefix.
func TestAudioWorkersForwardBothDirections(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	uiSess, hostSess, hostID := newControlPayloadPair(t, ctx, false)
	uiID, err := device.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	uiSink := &fakeSink{}
	hostSink := &fakeSink{}
	uiMgr := New(ctx, punch.Sockets{}, nil, uiID, uiSink, newDiscardLogger(), "")
	defer uiMgr.Close()
	hostMgr := New(ctx, punch.Sockets{}, nil, hostID, hostSink, newDiscardLogger(), "")
	defer hostMgr.Close()

	uiEntry := &entry{id: "915", number: 915, role: ipc.UI}
	if err := uiMgr.add(uiEntry); err != nil {
		t.Fatal(err)
	}
	uiEntry.state = Connected
	uiEntry.link = uiSess
	uiMgr.workersForLink(uiEntry, uiSess, make(chan error, 4))

	hostEntry := &entry{id: "915", number: 915, role: ipc.Host}
	if err := hostMgr.add(hostEntry); err != nil {
		t.Fatal(err)
	}
	hostEntry.state = Connected
	hostEntry.link = hostSess
	hostMgr.workersForLink(hostEntry, hostSess, make(chan error, 4))

	frame := testAudioFrame(t, 11)
	payload := testAudioMediaPayload(915, frame)
	hostMgr.Frame(ipc.Host, ipc.Audio, payload)

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if frames := uiSink.findFrames(ipc.UI, ipc.Audio); len(frames) > 0 {
			if !bytes.Equal(frames[0].data, payload) {
				t.Fatalf("forwarded payload = %x, want %x", frames[0].data, payload)
			}
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("timed out waiting for the audio frame to reach the controller sink")
}
