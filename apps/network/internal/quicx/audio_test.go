package quicx

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"net/netip"
	"testing"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
)

func TestAudioFrameRoundTrip(t *testing.T) {
	pcm := []byte{0x11, 0x22, 0x33, 0x44, 0x55, 0x66}
	f := AudioFrame{Seq: 7, SampleRate: 16000, Channels: 1, Format: ipc.AudioFormatS16LE, PCM: pcm}
	frame, err := EncodeAudioFrame(f)
	if err != nil {
		t.Fatalf("EncodeAudioFrame: %v", err)
	}
	if got := binary.LittleEndian.Uint32(frame[:4]); int(got) != ipc.AudioHeader+len(pcm) {
		t.Fatalf("length = %d, want %d", got, ipc.AudioHeader+len(pcm))
	}
	decoded, err := DecodeAudioFrame(frame)
	if err != nil {
		t.Fatalf("DecodeAudioFrame: %v", err)
	}
	if decoded.Seq != f.Seq || decoded.SampleRate != f.SampleRate ||
		decoded.Channels != f.Channels || decoded.Format != f.Format {
		t.Fatalf("decoded header = %+v, want %+v", decoded, f)
	}
	if !bytes.Equal(decoded.PCM, pcm) {
		t.Fatalf("decoded PCM = %x, want %x", decoded.PCM, pcm)
	}
}

func TestAudioFrameRejectsOversizeAndMalformed(t *testing.T) {
	// 24 KiB is the whole-frame cap, so this PCM alone exceeds it once the
	// 16-byte header is added.
	over := make([]byte, ipc.MaxAudioFrame-ipc.AudioHeader+1)
	if _, err := EncodeAudioFrame(AudioFrame{Seq: 1, SampleRate: 16000, Channels: 1, PCM: over}); err == nil {
		t.Fatal("EncodeAudioFrame accepted a frame above the 24 KiB cap")
	}
	// Exactly at the cap is valid.
	atCap := make([]byte, ipc.MaxAudioFrame-ipc.AudioHeader)
	if _, err := EncodeAudioFrame(AudioFrame{Seq: 1, SampleRate: 16000, Channels: 1, PCM: atCap}); err != nil {
		t.Fatalf("EncodeAudioFrame rejected an exactly 24 KiB frame: %v", err)
	}

	valid, err := EncodeAudioFrame(AudioFrame{Seq: 1, SampleRate: 16000, Channels: 1, PCM: []byte{1, 2}})
	if err != nil {
		t.Fatal(err)
	}
	cases := map[string][]byte{
		"truncated header": valid[:10],
		"short length":     append(append([]byte{}, valid[:4]...), valid[4:len(valid)-1]...),
		"length over cap":  append([]byte{}, valid...),
		"reserved set":     append([]byte{}, valid...),
	}
	binary.LittleEndian.PutUint32(cases["length over cap"][:4], ipc.MaxAudioFrame+1)
	cases["reserved set"][19] = 1
	for name, frame := range cases {
		if _, err := DecodeAudioFrame(frame); err == nil {
			t.Fatalf("DecodeAudioFrame accepted %s", name)
		}
	}
}

// authorizeAudioPair wires a loopback QUIC session with audio support.
func authorizeAudioPair(t *testing.T, ctx context.Context, id string, viewOnly bool, allow Permission) (client, host *Session) {
	t.Helper()
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	newPeer := func() (*Transport, *device.Identity, netip.AddrPort) {
		t.Helper()
		peerID, err := device.Load(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		socket, err := punch.Listen("ipv4", 0)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(socket.Close)
		sockets := punch.Sockets{IPv4: socket}
		tr, err := New(ctx, sockets, peerID)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(tr.Close)
		for _, candidate := range sockets.Gather(ctx, nil) {
			addr, err := punch.CandidateAddr(candidate)
			if err == nil && addr.Addr().IsLoopback() {
				return tr, peerID, addr
			}
		}
		t.Fatal("missing IPv4 loopback candidate")
		return nil, nil, netip.AddrPort{}
	}
	clientTr, clientID, _ := newPeer()
	hostTr, hostID, addr := newPeer()
	identity := func(id *device.Identity) PeerIdentity {
		return PeerIdentity{ID: id.ID, DeviceFingerprint: id.Fingerprint, CertFingerprint: device.CertFingerprint(id.Public)}
	}
	pending, stop := hostTr.Expect(id, identity(clientID))
	t.Cleanup(stop)
	conn, err := clientTr.Dial(ctx, addr, id, identity(hostID))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.CloseWithError(0, "test ended") })

	type authResult struct {
		session *Session
		err     error
	}
	hostResult := make(chan authResult, 1)
	go func() {
		h, err := pending.Accept(ctx)
		if err != nil {
			hostResult <- authResult{err: err}
			return
		}
		s, err := AuthorizeHost(ctx, h, allow, "", "")
		hostResult <- authResult{session: s, err: err}
	}()
	clientSess, err := AuthorizeClient(ctx, conn, id, "", viewOnly)
	if err != nil {
		t.Fatalf("AuthorizeClient: %v", err)
	}
	select {
	case res := <-hostResult:
		if res.err != nil {
			t.Fatalf("AuthorizeHost: %v", res.err)
		}
		return clientSess, res.session
	case <-ctx.Done():
		t.Fatal("timed out waiting for host authorization")
		return nil, nil
	}
}

func TestAudioViewOnlySessionReceivesAudio(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// The host grants control but the controller still chose view-only: this is
	// the layout where audio takes stream 8 and no input stream exists.
	client, host := authorizeAudioPair(t, ctx, "811", true, Permission{View: true, Control: true})
	if client.Permission.Control {
		t.Fatal("view-only client kept control permission")
	}
	if client.input != nil {
		t.Fatal("view-only client opened an input stream")
	}
	if !client.AudioAvailable() || !host.AudioAvailable() {
		t.Fatal("audio stream was not negotiated on both ends")
	}
	if got := client.audio.StreamID(); got != 8 {
		t.Fatalf("client audio stream id = %d, want 8", got)
	}
	if got := host.audio.StreamID(); got != 8 {
		t.Fatalf("host audio stream id = %d, want 8", got)
	}
	if host.InputExpected() {
		t.Fatal("host still expects an input stream for a view-only client")
	}

	frames := make(chan []byte, 4)
	go func() { _ = client.ReadAudio(func(frame []byte) { frames <- frame }) }()

	want, err := EncodeAudioFrame(AudioFrame{Seq: 3, SampleRate: 16000, Channels: 1, PCM: []byte{9, 8, 7, 6}})
	if err != nil {
		t.Fatal(err)
	}
	if err := host.WriteAudio(want); err != nil {
		t.Fatalf("WriteAudio: %v", err)
	}
	select {
	case got := <-frames:
		if !bytes.Equal(got, want) {
			t.Fatalf("received frame = %x, want %x", got, want)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for audio frame")
	}
}

func TestAudioControlSessionStreamOrderAndInput(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	client, host := authorizeAudioPair(t, ctx, "812", false, Permission{View: true, Control: true})
	if !client.AudioAvailable() || !host.AudioAvailable() {
		t.Fatal("audio stream was not negotiated on both ends")
	}
	if got := client.audio.StreamID(); got != 12 {
		t.Fatalf("client audio stream id = %d, want 12 (after input)", got)
	}
	if got := host.audio.StreamID(); got != 12 {
		t.Fatalf("host audio stream id = %d, want 12 (after input)", got)
	}
	if !host.InputExpected() || host.input == nil {
		t.Fatal("host did not pre-accept the input stream before audio")
	}

	inputs := make(chan string, 4)
	go func() {
		_ = host.ReadInput(ctx, func(raw json.RawMessage) { inputs <- string(raw) })
	}()
	if err := client.WriteInput([]byte(`{"kind":"key","code":4,"down":true}`)); err != nil {
		t.Fatalf("WriteInput: %v", err)
	}
	select {
	case got := <-inputs:
		if !bytes.Contains([]byte(got), []byte(`"kind":"key"`)) || !bytes.Contains([]byte(got), []byte(`"code":4`)) {
			t.Fatalf("host input = %s, want the key event", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for input on stream 8")
	}

	frames := make(chan []byte, 4)
	go func() { _ = client.ReadAudio(func(frame []byte) { frames <- frame }) }()
	want, err := EncodeAudioFrame(AudioFrame{Seq: 1, SampleRate: 16000, Channels: 1, PCM: []byte{1, 2, 3, 4}})
	if err != nil {
		t.Fatal(err)
	}
	if err := host.WriteAudio(want); err != nil {
		t.Fatalf("WriteAudio: %v", err)
	}
	select {
	case got := <-frames:
		if !bytes.Equal(got, want) {
			t.Fatalf("received frame = %x, want %x", got, want)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for audio frame")
	}
}
