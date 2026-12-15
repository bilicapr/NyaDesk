package session

import (
	"context"
	"encoding/json"
	"runtime"
	"slices"
	"testing"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

func TestVideoCodecIntersectionRequiresH264Fallback(t *testing.T) {
	for _, offer := range [][]string{{}, {codecHEVC}, {"av1"}} {
		if codecs := intersectVideoCodecs(offer, true); codecs != nil {
			t.Errorf("offer %v returned %v without H.264", offer, codecs)
		}
	}
	if codecs := intersectVideoCodecs(nil, true); !slices.Equal(codecs, []string{codecH264}) {
		t.Fatalf("legacy offer returned %v, want H.264", codecs)
	}
}

func TestVideoCodecNegotiationAcrossReconnects(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	log := newDiscardLogger()

	newPeer := func() (*Manager, *fakeSink) {
		t.Helper()
		id, err := device.Load(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		socket, err := punch.Listen("ipv4", 0, log)
		if err != nil {
			t.Fatal(err)
		}
		sockets := punch.Sockets{IPv4: socket}
		transport, err := quicx.New(ctx, sockets, id, log)
		if err != nil {
			sockets.Close()
			t.Fatal(err)
		}
		sink := &fakeSink{}
		peer := NewOwned(ctx, sockets, transport, id, sink, log, "")
		t.Cleanup(peer.Close)
		return peer, sink
	}
	controller, uiSink := newPeer()
	host, hostSink := newPeer()
	host.SetLocalPlatform("Android")

	// Keep the host's stored preference constant across all connections.
	policy := Policy{Codec: codecHEVC, UIOnline: true, AllowControl: true}
	for _, tc := range []struct {
		name                     string
		hasHEVC                  bool
		legacyOffer, legacyReply bool
	}{
		{name: "h264-only"},
		{name: "hevc-capable", hasHEVC: true},
		{name: "legacy-controller", legacyOffer: true},
		{name: "legacy-host", legacyReply: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			uiSignals, hostSignals := newFakeSignaler(), newFakeSignaler()
			offered := []string{codecH264}
			if tc.hasHEVC {
				offered = append(offered, codecHEVC)
			}
			// F-06: the legacy H.264 fallback is a control-class 'quality'
			// action; a view-only controller is no longer allowed to send it.
			mode := "view"
			if tc.legacyReply {
				mode = "control"
			}
			sid, err := controller.Start(uiSignals, host.id.ID, host.id.Fingerprint, "", mode,
				"", "Controller", "Test", nil, StartOption{VideoCodecs: offered})
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = controller.CloseSession(ipc.UI, sid) }()

			receive := func(signaler *fakeSignaler, kind string) signal.Payload {
				t.Helper()
				for {
					select {
					case rec := <-signaler.ch:
						if rec.payload.Kind != kind {
							continue
						}
						wire, err := json.Marshal(rec.payload)
						if err != nil {
							t.Fatal(err)
						}
						var payload signal.Payload
						if err := json.Unmarshal(wire, &payload); err != nil {
							t.Fatal(err)
						}
						return payload
					case <-ctx.Done():
						t.Fatalf("waiting for %s: %v", kind, ctx.Err())
					}
				}
			}
			offer := receive(uiSignals, "offer")
			if !slices.Equal(offer.VideoCodecs, offered) {
				t.Fatalf("offer codecs = %v, want %v", offer.VideoCodecs, offered)
			}
			if tc.legacyOffer {
				offer.VideoCodecs = nil
			}
			host.Signal(hostSignals, controller.id.ID, offer, controller.id.Fingerprint, nil, policy)

			wantCodec, wantCodecs := codecH264, []string{codecH264}
			if (runtime.GOOS == "windows" || runtime.GOOS == "android") && tc.hasHEVC {
				wantCodec = codecHEVC
				wantCodecs = append(wantCodecs, codecHEVC)
			}
			offers := hostSink.findEvents(ipc.Host, "session.incoming")
			if len(offers) == 0 {
				t.Fatal("host did not receive an incoming session")
			}
			incoming := offers[len(offers)-1].data.(map[string]any)
			if incoming["session_id"] != sid || incoming["codec"] != wantCodec ||
				!slices.Equal(incoming["video_codecs"].([]string), wantCodecs) {
				t.Fatalf("incoming capture options = %v, want session %s and codec %s in %v", incoming, sid, wantCodec, wantCodecs)
			}

			allow := quicx.Permission{View: true}
			if tc.legacyReply {
				allow.Control = true
			}
			if err := host.Accept(sid, allow); err != nil {
				t.Fatal(err)
			}
			answer := receive(hostSignals, "answer")
			if !slices.Equal(answer.VideoCodecs, wantCodecs) {
				t.Fatalf("answer codecs = %v, want %v", answer.VideoCodecs, wantCodecs)
			}
			if tc.legacyReply {
				answer.VideoCodecs = nil
			}
			controller.Signal(uiSignals, host.id.ID, answer, host.id.Fingerprint, nil, Policy{})
			wait := func(what string, predicate func() bool) {
				t.Helper()
				for !predicate() {
					select {
					case <-ctx.Done():
						t.Fatalf("waiting for %s: %v", what, ctx.Err())
					case <-time.After(5 * time.Millisecond):
					}
				}
			}
			wait("controller connected with negotiated codecs", func() bool {
				for _, event := range uiSink.findEvents(ipc.UI, "session.state") {
					state := event.data.(stateEvent)
					if state.SessionID != sid {
						continue
					}
					if state.State == Failed {
						t.Fatalf("connection failed: %+v", state.Error)
					}
					if state.State == Connected {
						if state.PeerPlatform != "Android" {
							t.Fatalf("controller peer_platform = %q, want Android", state.PeerPlatform)
						}
						if !slices.Equal(state.VideoCodecs, wantCodecs) {
							t.Fatalf("connected codecs = %v, want %v", state.VideoCodecs, wantCodecs)
						}
						return true
					}
				}
				return false
			})
			// Host-side state events describe the controlled machine itself and
			// must not carry peer_platform (that field is controller-only).
			for _, event := range hostSink.findEvents(ipc.Host, "session.state") {
				state := event.data.(stateEvent)
				if state.SessionID == sid && state.PeerPlatform != "" {
					t.Fatalf("host state event leaked peer_platform %q", state.PeerPlatform)
				}
			}
			if tc.legacyReply {
				wait("legacy H.264 switch request", func() bool {
					for _, event := range hostSink.findEvents(ipc.Host, "session.control") {
						data := event.data.(map[string]any)
						if data["session_id"] == sid && data["action"] == "quality" && data["codec"] == codecH264 {
							return true
						}
					}
					return false
				})
			}
		})
	}
}
