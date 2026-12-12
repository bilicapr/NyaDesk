package quicx

import (
	"bytes"
	"context"
	"errors"
	"net/netip"
	"testing"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
)

func TestTLSPinsAndViewOnlyStreams(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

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

	passwordPending, stopPassword := host.Expect("41", peer(clientID))
	defer stopPassword()
	badPassword, err := client.Dial(ctx, addr, "41", peer(hostID))
	if err != nil {
		t.Fatal(err)
	}
	defer badPassword.CloseWithError(0, "test ended")
	passwordResult := make(chan error, 1)
	go func() {
		h, err := passwordPending.Accept(ctx)
		if err == nil {
			_, err = AuthorizeHost(ctx, h, Permission{View: true}, "test-password", "")
		}
		passwordResult <- err
	}()
	if _, err := AuthorizeClient(ctx, badPassword, "41", "incorrect", false); !errors.Is(err, ErrAuth) {
		t.Fatalf("wrong password client: %v", err)
	}
	badPassword.CloseWithError(0, "test ended")
	if err := <-passwordResult; !errors.Is(err, ErrAuth) {
		t.Fatalf("wrong password host: %v", err)
	}

	pending, stop := host.Expect("42", peer(clientID))
	defer stop()
	wrongPin := peer(hostID)
	wrongPin.CertFingerprint = device.CertFingerprint(clientID.Public)
	if conn, err := client.Dial(ctx, addr, "42", wrongPin); err == nil {
		conn.CloseWithError(0, "test ended")
		t.Fatal("accepted wrong certificate fingerprint")
	}
	wrongPin = peer(hostID)
	wrongPin.DeviceFingerprint = clientID.Fingerprint
	if conn, err := client.Dial(ctx, addr, "42", wrongPin); err == nil {
		conn.CloseWithError(0, "test ended")
		t.Fatal("accepted wrong paired public key fingerprint")
	}

	conn, err := client.Dial(ctx, addr, "42", peer(hostID))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseWithError(0, "test ended")
	hostResult := make(chan error, 1)
	go func() {
		h, err := pending.Accept(ctx)
		if err == nil {
			_, err = AuthorizeHost(ctx, h, Permission{View: true, Control: true}, "test-password", "Android")
		}
		hostResult <- err
	}()
	session, err := AuthorizeClient(ctx, conn, "42", "test-password", true)
	if err != nil {
		t.Fatal(err)
	}
	if got := session.PeerPlatform(); got != "Android" {
		t.Fatalf("PeerPlatform() = %q, want Android", got)
	}
	if err := <-hostResult; err != nil {
		t.Fatal(err)
	}
	if !session.Permission.View || session.Permission.Control || session.input != nil {
		t.Fatal("view-only client opened an input stream")
	}
	if err := session.WriteInput([]byte(`{"kind":"key","code":4,"down":true}`)); !errors.Is(err, ErrAuth) {
		t.Fatalf("view-only input: %v", err)
	}
}

func TestVideoStreamReuseWriteBufAndBufferedRead(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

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

	pending, stop := host.Expect("99", peer(clientID))
	defer stop()
	conn, err := client.Dial(ctx, addr, "99", peer(hostID))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseWithError(0, "test ended")

	hostCh := make(chan *Session, 1)
	errCh := make(chan error, 1)
	go func() {
		h, err := pending.Accept(ctx)
		if err != nil {
			errCh <- err
			return
		}
		s, err := AuthorizeHost(ctx, h, Permission{View: true}, "", "")
		if err != nil {
			errCh <- err
			return
		}
		hostCh <- s
	}()

	clientSess, err := AuthorizeClient(ctx, conn, "99", "", true)
	if err != nil {
		t.Fatal(err)
	}
	// Legacy hosts omit platform from auth_ok; the controller must see "".
	if got := clientSess.PeerPlatform(); got != "" {
		t.Fatalf("legacy PeerPlatform() = %q, want empty", got)
	}
	var hostSess *Session
	select {
	case hostSess = <-hostCh:
	case err := <-errCh:
		t.Fatal(err)
	}

	sizes := []int{ipc.VideoHeader + 128, 96 * 1024, ipc.VideoHeader + 1024, ipc.VideoHeader + 512}
	want := make([][]byte, len(sizes))
	for i, sz := range sizes {
		b := make([]byte, sz)
		for j := range b {
			b[j] = byte((i*37 + j) & 0xff)
		}
		want[i] = b
	}

	gotCh := make(chan [][]byte, 1)
	readErrCh := make(chan error, 1)
	go func() {
		var received [][]byte
		err := clientSess.ReadVideo(func(frame []byte) {
			received = append(received, frame)
			if len(received) == len(want) {
				gotCh <- received
			}
		})
		readErrCh <- err
	}()

	var maxCap int
	var backingPtr *byte
	for i, frame := range want {
		if err := hostSess.WriteVideo(frame); err != nil {
			t.Fatalf("WriteVideo frame %d: %v", i, err)
		}
		if i == 1 {
			maxCap = cap(hostSess.videoWriteBuf)
			backingPtr = &hostSess.videoWriteBuf[0]
		} else if i > 1 {
			if cap(hostSess.videoWriteBuf) != maxCap || &hostSess.videoWriteBuf[0] != backingPtr {
				t.Fatalf("frame %d reallocated videoWriteBuf: cap=%d want=%d", i, cap(hostSess.videoWriteBuf), maxCap)
			}
		}
	}

	select {
	case received := <-gotCh:
		for i := range want {
			if !bytes.Equal(received[i], want[i]) {
				t.Fatalf("frame %d payload mismatch (len=%d want=%d)", i, len(received[i]), len(want[i]))
			}
		}
	case err := <-readErrCh:
		t.Fatalf("ReadVideo stopped early: %v", err)
	case <-ctx.Done():
		t.Fatal("timed out waiting for video frames")
	}
}
