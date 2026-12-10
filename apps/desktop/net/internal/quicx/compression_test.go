package quicx

import (
	"bytes"
	"compress/flate"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"math"
	"net/netip"
	"strings"
	"testing"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
)

func openTestSessionPair(t *testing.T, ctx context.Context, allow Permission) (clientSess, hostSess *Session) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	t.Helper()
	newPeer := func() (*Transport, *device.Identity, netip.AddrPort) {
		t.Helper()
		id, err := device.Load(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		socket, err := punch.Listen("ipv4", 0)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(socket.Close)
		sockets := punch.Sockets{IPv4: socket}
		tr, err := New(ctx, sockets, id)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(tr.Close)
		for _, candidate := range sockets.Gather(ctx, nil) {
			addr, err := punch.CandidateAddr(candidate)
			if err == nil && addr.Addr().IsLoopback() {
				return tr, id, addr
			}
		}
		t.Fatal("missing IPv4 loopback candidate")
		return nil, nil, netip.AddrPort{}
	}

	client, clientID, _ := newPeer()
	host, hostID, addr := newPeer()
	peer := func(id *device.Identity) PeerIdentity {
		return PeerIdentity{ID: id.ID, DeviceFingerprint: id.Fingerprint, CertFingerprint: device.CertFingerprint(id.Public)}
	}

	pending, stop := host.Expect("777", peer(clientID))
	defer stop()
	conn, err := client.Dial(ctx, addr, "777", peer(hostID))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.CloseWithError(0, "test ended") })

	hostCh := make(chan *Session, 1)
	errCh := make(chan error, 1)
	go func() {
		h, err := pending.Accept(ctx)
		if err != nil {
			errCh <- err
			return
		}
		s, err := AuthorizeHost(ctx, h, allow, "", "")
		if err != nil {
			errCh <- err
			return
		}
		hostCh <- s
	}()

	cs, err := AuthorizeClient(ctx, conn, "777", "", !allow.Control)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case hs := <-hostCh:
		return cs, hs
	case err := <-errCh:
		t.Fatal(err)
	}
	return nil, nil
}

func TestBinaryInputWireEncoding(t *testing.T) {
	var buf [6]byte

	if f, ok := encodeBinaryInput(json.RawMessage(`{"kind":"mouse_move","screen":1,"x":0.5,"y":0.25}`), &buf); !ok || len(f) != 6 || f[0] != binInputMouseMove || f[1] != 1 {
		t.Fatalf("mouse_move encode = (%x, %v)", f, ok)
	}
	if f, ok := encodeBinaryInput(json.RawMessage(`{"kind":"mouse_button","button":2,"down":true}`), &buf); !ok || len(f) != 3 || f[0] != binInputMouseButton || f[1] != 2 || f[2] != 1 {
		t.Fatalf("mouse_button encode = (%x, %v)", f, ok)
	}
	if f, ok := encodeBinaryInput(json.RawMessage(`{"kind":"key","code":300,"down":false}`), &buf); !ok || len(f) != 4 || f[0] != binInputKey || f[3] != 0 {
		t.Fatalf("key encode = (%x, %v)", f, ok)
	}
	if f, ok := encodeBinaryInput(json.RawMessage(`{"kind":"wheel","dx":-120,"dy":240}`), &buf); !ok || len(f) != 5 || f[0] != binInputWheel {
		t.Fatalf("wheel encode = (%x, %v)", f, ok)
	}
	// Fractional wheel must fall back to JSON.
	if _, ok := encodeBinaryInput(json.RawMessage(`{"kind":"wheel","dx":0,"dy":1.5}`), &buf); ok {
		t.Fatal("fractional wheel should fall back to JSON")
	}
	// key_text must fall back to JSON.
	if _, ok := encodeBinaryInput(json.RawMessage(`{"kind":"key_text","text":"你好"}`), &buf); ok {
		t.Fatal("key_text should fall back to JSON")
	}
}

func TestBinaryInputAndJSONFallbackRoundtrip(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	clientSess, hostSess := openTestSessionPair(t, ctx, Permission{View: true, Control: true})
	if !clientSess.binInput || !clientSess.deflateCtrl || !hostSess.binInput || !hostSess.deflateCtrl {
		t.Fatalf("expected caps negotiated: client=(%v,%v) host=(%v,%v)",
			clientSess.binInput, clientSess.deflateCtrl, hostSess.binInput, hostSess.deflateCtrl)
	}

	events := []json.RawMessage{
		json.RawMessage(`{"kind":"mouse_move","screen":0,"x":0.512345,"y":0.345678}`),
		json.RawMessage(`{"kind":"mouse_button","button":1,"down":true}`),
		json.RawMessage(`{"kind":"mouse_button","button":1,"down":false}`),
		json.RawMessage(`{"kind":"key","code":42,"down":true}`),
		json.RawMessage(`{"kind":"key","code":42,"down":false}`),
		json.RawMessage(`{"kind":"wheel","dx":-120,"dy":360}`),
		json.RawMessage(`{"kind":"wheel","dx":0.5,"dy":-1.25}`),
		json.RawMessage(`{"kind":"key_text","text":"Hello 世界"}`),
	}

	gotCh := make(chan []json.RawMessage, 1)
	errCh := make(chan error, 1)
	go func() {
		var received []json.RawMessage
		err := hostSess.ReadInput(ctx, func(raw json.RawMessage) {
			cp := append(json.RawMessage(nil), raw...)
			received = append(received, cp)
			if len(received) == len(events) {
				gotCh <- received
			}
		})
		errCh <- err
	}()

	for i, ev := range events {
		if err := clientSess.WriteInput(ev); err != nil {
			t.Fatalf("WriteInput[%d]: %v", i, err)
		}
	}

	var received []json.RawMessage
	select {
	case received = <-gotCh:
	case err := <-errCh:
		t.Fatalf("ReadInput failed: %v", err)
	case <-ctx.Done():
		t.Fatal("timed out waiting for input events")
	}

	// Verify decoded values.
	var mm struct {
		Kind   string  `json:"kind"`
		Screen uint8   `json:"screen"`
		X      float64 `json:"x"`
		Y      float64 `json:"y"`
	}
	if err := json.Unmarshal(received[0], &mm); err != nil || mm.Kind != "mouse_move" || mm.Screen != 0 ||
		math.Abs(mm.X-0.512345) > 0.0001 || math.Abs(mm.Y-0.345678) > 0.0001 {
		t.Fatalf("mouse_move mismatch: raw=%s parsed=%+v err=%v", received[0], mm, err)
	}

	var mb struct {
		Kind   string `json:"kind"`
		Button uint8  `json:"button"`
		Down   bool   `json:"down"`
	}
	if err := json.Unmarshal(received[1], &mb); err != nil || mb.Kind != "mouse_button" || mb.Button != 1 || !mb.Down {
		t.Fatalf("mouse_button down mismatch: %s", received[1])
	}
	if err := json.Unmarshal(received[2], &mb); err != nil || mb.Kind != "mouse_button" || mb.Button != 1 || mb.Down {
		t.Fatalf("mouse_button up mismatch: %s", received[2])
	}

	var ke struct {
		Kind string `json:"kind"`
		Code uint16 `json:"code"`
		Down bool   `json:"down"`
	}
	if err := json.Unmarshal(received[3], &ke); err != nil || ke.Kind != "key" || ke.Code != 42 || !ke.Down {
		t.Fatalf("key down mismatch: %s", received[3])
	}
	if err := json.Unmarshal(received[4], &ke); err != nil || ke.Kind != "key" || ke.Code != 42 || ke.Down {
		t.Fatalf("key up mismatch: %s", received[4])
	}

	var wh struct {
		Kind string  `json:"kind"`
		DX   float64 `json:"dx"`
		DY   float64 `json:"dy"`
	}
	if err := json.Unmarshal(received[5], &wh); err != nil || wh.Kind != "wheel" || wh.DX != -120 || wh.DY != 360 {
		t.Fatalf("wheel int mismatch: %s", received[5])
	}
	if err := json.Unmarshal(received[6], &wh); err != nil || wh.Kind != "wheel" || wh.DX != 0.5 || wh.DY != -1.25 {
		t.Fatalf("wheel fractional JSON fallback mismatch: %s", received[6])
	}

	var kt struct {
		Kind string `json:"kind"`
		Text string `json:"text"`
	}
	if err := json.Unmarshal(received[7], &kt); err != nil || kt.Kind != "key_text" || kt.Text != "Hello 世界" {
		t.Fatalf("key_text JSON fallback mismatch: %s", received[7])
	}
}

func TestLegacyPeerNoCapsUsesPlainJSON(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	if got := intersectCaps(nil); len(got) != 0 {
		t.Fatalf("intersectCaps(nil) = %v, want empty", got)
	}
	if got := intersectCaps([]string{"unknown_cap"}); len(got) != 0 {
		t.Fatalf("intersectCaps(unknown) = %v, want empty", got)
	}

	clientSess, hostSess := openTestSessionPair(t, ctx, Permission{View: true, Control: true})
	// Simulate legacy negotiation with no capabilities.
	clientSess.binInput = false
	clientSess.deflateCtrl = false
	hostSess.binInput = false
	hostSess.deflateCtrl = false

	want := json.RawMessage(`{"kind":"mouse_move","screen":0,"x":0.25,"y":0.75}`)
	gotCh := make(chan json.RawMessage, 1)
	go func() {
		_ = hostSess.ReadInput(ctx, func(raw json.RawMessage) {
			gotCh <- append(json.RawMessage(nil), raw...)
		})
	}()
	if err := clientSess.WriteInput(want); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-gotCh:
		if !bytes.Equal(got, want) {
			t.Fatalf("legacy JSON input = %s, want %s", got, want)
		}
	case <-ctx.Done():
		t.Fatal("timed out waiting for legacy input")
	}
}

func TestControlDeflateRoundtripAndZipBombCap(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	// Small payload (< 512B) must not be compressed.
	if _, ok := compressControl([]byte(`{"action":"ping"}`)); ok {
		t.Fatal("small payload should not be compressed")
	}

	// Incompressible random bytes must not be sent as control_z (base64 expands size).
	randBytes := make([]byte, 1024)
	if _, err := rand.Read(randBytes); err != nil {
		t.Fatal(err)
	}
	if _, ok := compressControl(randBytes); ok {
		t.Fatal("incompressible random payload should fall back to uncompressed")
	}

	// Zip-bomb test: 2 MiB of zeros compresses tiny, but decompressControl must reject > 1 MiB.
	var bombBuf bytes.Buffer
	fw, err := flate.NewWriter(&bombBuf, flate.BestCompression)
	if err != nil {
		t.Fatal(err)
	}
	zeros := make([]byte, 2<<20)
	if _, err := fw.Write(zeros); err != nil {
		t.Fatal(err)
	}
	if err := fw.Close(); err != nil {
		t.Fatal(err)
	}
	bombB64 := base64.StdEncoding.EncodeToString(bombBuf.Bytes())
	if _, err := decompressControl(bombB64); !errors.Is(err, ipc.ErrFrameSize) {
		t.Fatalf("zip bomb decompressControl err = %v, want ErrFrameSize", err)
	}

	// Full QUIC control_z + plain control roundtrip.
	clientSess, hostSess := openTestSessionPair(t, ctx, Permission{View: true, Control: true})
	smallMsg := json.RawMessage(`{"action":"force_idr"}`)
	largeText := strings.Repeat("NyaDesk clipboard sync line 0123456789\n", 400) // ~15.6 KiB
	largeMsg, err := json.Marshal(map[string]string{"action": "clipboard", "text": largeText})
	if err != nil {
		t.Fatal(err)
	}
	if b64, ok := compressControl(largeMsg); !ok || len(b64) >= len(largeMsg) {
		t.Fatalf("expected largeMsg (%d B) to compress cleanly, ok=%v b64len=%d", len(largeMsg), ok, len(b64))
	}

	gotCh := make(chan json.RawMessage, 2)
	go func() {
		_ = hostSess.ServeControl(nil, func(raw json.RawMessage) {
			gotCh <- append(json.RawMessage(nil), raw...)
		})
	}()

	if err := clientSess.SendControl(smallMsg); err != nil {
		t.Fatalf("SendControl(small): %v", err)
	}
	if err := clientSess.SendControl(largeMsg); err != nil {
		t.Fatalf("SendControl(large): %v", err)
	}

	for i, want := range []json.RawMessage{smallMsg, largeMsg} {
		select {
		case got := <-gotCh:
			if !bytes.Equal(got, want) {
				t.Fatalf("control[%d] mismatch: len=%d want=%d", i, len(got), len(want))
			}
		case <-ctx.Done():
			t.Fatalf("timed out waiting for control[%d]", i)
		}
	}
}
