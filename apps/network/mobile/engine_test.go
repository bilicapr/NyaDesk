package mobile

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/signal"
)

type testEvent struct {
	role  string
	event string
	data  map[string]any
}

type testRecorder struct {
	events chan testEvent
	videos chan []byte
	inputs chan map[string]any
	audios chan testAudio
	files  chan testFile
}

type testAudio struct {
	sessionID  uint64
	pcm        []byte
	sampleRate int
	channels   int
}

type testFile struct {
	sessionID uint64
	action    string
	payload   map[string]any
}

func newTestRecorder() *testRecorder {
	return &testRecorder{
		events: make(chan testEvent, 128),
		videos: make(chan []byte, 32),
		inputs: make(chan map[string]any, 64),
		audios: make(chan testAudio, 32),
		files:  make(chan testFile, 32),
	}
}

func (r *testRecorder) OnEvent(role, event string, dataJSON []byte) {
	var m map[string]any
	_ = json.Unmarshal(dataJSON, &m)
	r.events <- testEvent{role: role, event: event, data: m}
}

func (r *testRecorder) OnVideoFrame(frame []byte) {
	cp := append([]byte(nil), frame...)
	r.videos <- cp
}

func (r *testRecorder) OnInputEvent(eventJSON []byte) {
	var m map[string]any
	_ = json.Unmarshal(eventJSON, &m)
	r.inputs <- m
}

func (r *testRecorder) OnAudio(sessionID uint64, pcm []byte, sampleRate, channels int) {
	r.audios <- testAudio{
		sessionID:  sessionID,
		pcm:        append([]byte(nil), pcm...),
		sampleRate: sampleRate,
		channels:   channels,
	}
}

func (r *testRecorder) OnFileEvent(sessionID uint64, action string, payloadJSON []byte) {
	var m map[string]any
	_ = json.Unmarshal(payloadJSON, &m)
	r.files <- testFile{sessionID: sessionID, action: action, payload: m}
}

func (r *testRecorder) waitEvent(t *testing.T, timeout time.Duration, pred func(testEvent) bool) testEvent {
	t.Helper()
	deadline := time.NewTimer(timeout)
	defer deadline.Stop()
	for {
		select {
		case ev := <-r.events:
			if pred(ev) {
				return ev
			}
		case <-deadline.C:
			t.Fatalf("timed out waiting for event")
		}
	}
}

// testSignalServer implements the subset of NyaDesk Worker HTTP + WS API
// needed for end-to-end mobile.Engine tests over loopback.
type testSignalServer struct {
	mu         sync.Mutex
	challenges map[string]struct {
		pub   ed25519.PublicKey
		value string
	}
	tokens  map[string]string
	peers   map[string]signal.Peer
	codes   map[string]string
	sockets map[string]*websocket.Conn
}

func newTestSignalServer() *testSignalServer {
	return &testSignalServer{
		challenges: make(map[string]struct {
			pub   ed25519.PublicKey
			value string
		}),
		tokens:  make(map[string]string),
		peers:   make(map[string]signal.Peer),
		codes:   make(map[string]string),
		sockets: make(map[string]*websocket.Conn),
	}
}

func randB64(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return base64.StdEncoding.EncodeToString(b)
}

func (s *testSignalServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	token := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if r.Method == http.MethodGet && r.URL.Path == "/v1/ws" {
		s.handleWS(w, r, token)
		return
	}
	var p struct {
		DeviceID  string `json:"device_id"`
		PubKey    string `json:"pubkey_b64"`
		Challenge string `json:"challenge_b64"`
		Signature string `json:"signature_b64"`
		Code      string `json:"code"`
	}
	_ = json.NewDecoder(r.Body).Decode(&p)
	w.Header().Set("Content-Type", "application/json")
	s.mu.Lock()
	defer s.mu.Unlock()
	switch r.URL.Path {
	case "/v1/devices/begin":
		pub, _ := base64.StdEncoding.DecodeString(p.PubKey)
		ch := randB64(24)
		s.challenges[p.DeviceID] = struct {
			pub   ed25519.PublicKey
			value string
		}{pub: pub, value: ch}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"challenge_b64": ch,
			"expires_at":    time.Now().Add(5 * time.Minute).UnixMilli(),
		})
	case "/v1/devices/complete":
		c, ok := s.challenges[p.DeviceID]
		sig, _ := base64.StdEncoding.DecodeString(p.Signature)
		if !ok || !ed25519.Verify(c.pub, []byte("NyaDesk-register:"+p.DeviceID+":"+c.value), sig) {
			w.WriteHeader(401)
			_ = json.NewEncoder(w).Encode(&signal.Fault{Code: "AUTH_FAILED", Message: "bad sig"})
			return
		}
		tok := randB64(24)
		s.tokens[tok] = p.DeviceID
		s.peers[p.DeviceID] = signal.Peer{DeviceID: p.DeviceID, Fingerprint: device.Fingerprint(c.pub), Online: true}
		_ = json.NewEncoder(w).Encode(map[string]string{"device_token": tok, "device_id": p.DeviceID})
	case "/v1/pairings":
		id := s.tokens[token]
		if id == "" {
			w.WriteHeader(401)
			return
		}
		code := p.Code
		if code == "" {
			n, _ := rand.Int(rand.Reader, big.NewInt(1000000))
			code = fmt.Sprintf("%06d", n.Int64())
		}
		s.codes[code] = id
		_ = json.NewEncoder(w).Encode(signal.Pairing{
			Code:      code,
			ExpiresAt: time.Now().Add(5 * time.Minute).UnixMilli(),
		})
	case "/v1/pairings/lookup":
		if s.tokens[token] == "" {
			w.WriteHeader(401)
			return
		}
		owner, ok := s.codes[p.Code]
		if !ok {
			w.WriteHeader(404)
			_ = json.NewEncoder(w).Encode(&signal.Fault{Code: "PAIR_CODE_INVALID", Message: "not found"})
			return
		}
		delete(s.codes, p.Code)
		_ = json.NewEncoder(w).Encode(s.peers[owner])
	default:
		w.WriteHeader(404)
	}
}

func (s *testSignalServer) handleWS(w http.ResponseWriter, r *http.Request, token string) {
	s.mu.Lock()
	id := s.tokens[token]
	s.mu.Unlock()
	if id == "" {
		w.WriteHeader(401)
		return
	}
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer conn.CloseNow()
	var hello signal.Message
	if err := wsjson.Read(r.Context(), conn, &hello); err != nil {
		return
	}
	if err := wsjson.Write(r.Context(), conn, signal.Message{Type: "hello_ok", DeviceID: id, Proto: 1}); err != nil {
		return
	}
	s.mu.Lock()
	s.sockets[id] = conn
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		if s.sockets[id] == conn {
			delete(s.sockets, id)
		}
		s.mu.Unlock()
	}()
	for {
		var msg signal.Message
		if err := wsjson.Read(r.Context(), conn, &msg); err != nil {
			return
		}
		switch msg.Type {
		case "ping":
			_ = wsjson.Write(r.Context(), conn, signal.Message{Type: "pong", Time: msg.Time})
		case "signal":
			s.mu.Lock()
			dst := s.sockets[msg.To]
			s.mu.Unlock()
			if dst != nil {
				_ = wsjson.Write(r.Context(), dst, signal.Message{
					Type:    "signal",
					From:    id,
					Payload: msg.Payload,
				})
			}
		}
	}
}

func TestEngineDeviceInfoSettingsAndNetworkChange(t *testing.T) {
	dir := t.TempDir()
	rec := newTestRecorder()
	eng, err := Start(Config{
		DataDir:       dir,
		DeviceName:    "Pixel-Test",
		Platform:      "android",
		DisableSignal: true,
		LogWriter:     io.Discard,
	}, rec)
	if err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	defer eng.Close()

	if !device.ValidID(eng.DeviceID()) {
		t.Fatalf("invalid device id: %q", eng.DeviceID())
	}

	raw := eng.CallJSON(context.Background(), RoleUI, "device.info", []byte(`{}`))
	var env struct {
		OK     bool           `json:"ok"`
		Result map[string]any `json:"result"`
	}
	if err := json.Unmarshal(raw, &env); err != nil || !env.OK {
		t.Fatalf("device.info failed: %s", raw)
	}
	if env.Result["device_id"] != eng.DeviceID() || env.Result["platform"] != "android" || env.Result["name"] != "Pixel-Test" {
		t.Fatalf("unexpected device.info: %+v", env.Result)
	}

	// device.info must expose the same non-secret connection/LAN flags as the CLI daemon.
	if env.Result["allow_connections"] != true || env.Result["prefer_physical_udp"] != false {
		t.Fatalf("device.info connection flags = %v/%v, want true/false", env.Result["allow_connections"], env.Result["prefer_physical_udp"])
	}
	if _, ok := env.Result["pairing_custom_code"]; ok {
		t.Fatalf("device.info exposed pairing_custom_code: %+v", env.Result)
	}
	if _, ok := env.Result["relay_token"]; ok {
		t.Fatalf("device.info exposed relay_token: %+v", env.Result)
	}

	// Update settings and confirm persistence
	upd := eng.CallJSON(context.Background(), RoleUI, "settings.update", []byte(`{"fps":30,"bitrate_kbps":4000,"codec":"hevc","resolution":"720p","auto_accept":true,"allow_connections":false,"prefer_physical_udp":true,"enable_relay":true}`))
	if err := json.Unmarshal(upd, &env); err != nil || !env.OK {
		t.Fatalf("settings.update failed: %s", upd)
	}
	infoRaw := eng.CallJSON(context.Background(), RoleUI, "device.info", []byte(`{}`))
	var infoEnv struct {
		OK     bool           `json:"ok"`
		Result map[string]any `json:"result"`
	}
	if err := json.Unmarshal(infoRaw, &infoEnv); err != nil || !infoEnv.OK {
		t.Fatalf("device.info after update failed: %s", infoRaw)
	}
	if infoEnv.Result["allow_connections"] != false || infoEnv.Result["prefer_physical_udp"] != true {
		t.Fatalf("device.info after update = allow_connections %v prefer_physical_udp %v, want false/true", infoEnv.Result["allow_connections"], infoEnv.Result["prefer_physical_udp"])
	}

	// Invalid settings must fail with NOT_SUPPORTED
	bad := eng.CallJSON(context.Background(), RoleUI, "settings.update", []byte(`{"fps":999}`))
	var badEnv CallEnvelope
	if err := json.Unmarshal(bad, &badEnv); err != nil || badEnv.OK || badEnv.Error == nil || badEnv.Error.Code != "NOT_SUPPORTED" {
		t.Fatalf("expected NOT_SUPPORTED for bad fps, got: %s", bad)
	}

	// NotifyNetworkChanged must emit network.changed
	eng.NotifyNetworkChanged()
	ev := rec.waitEvent(t, 2*time.Second, func(e testEvent) bool {
		return e.event == "network.changed"
	})
	if ev.data["ok"] != true {
		t.Fatalf("unexpected network.changed payload: %+v", ev.data)
	}

	// Restart against same DataDir and verify identity + settings persisted
	origID := eng.DeviceID()
	eng.Close()

	eng2, err := Start(Config{
		DataDir:       dir,
		DeviceName:    "Pixel-Test",
		Platform:      "android",
		DisableSignal: true,
		LogWriter:     io.Discard,
	}, rec)
	if err != nil {
		t.Fatalf("restart Start failed: %v", err)
	}
	defer eng2.Close()

	if eng2.DeviceID() != origID {
		t.Fatalf("device id changed across restart: got %s want %s", eng2.DeviceID(), origID)
	}
	raw2 := eng2.CallJSON(context.Background(), RoleUI, "device.info", []byte(`{}`))
	env = struct {
		OK     bool           `json:"ok"`
		Result map[string]any `json:"result"`
	}{}
	if err := json.Unmarshal(raw2, &env); err != nil || !env.OK {
		t.Fatalf("second device.info failed: %s", raw2)
	}
	if env.Result["codec"] != "hevc" || env.Result["resolution"] != "720p" || env.Result["auto_accept"] != true || env.Result["allow_connections"] != false || env.Result["prefer_physical_udp"] != true {
		t.Fatalf("settings did not persist: %+v", env.Result)
	}
}

func TestEngineEndToEndQUICSession(t *testing.T) {
	sigSrv := httptest.NewServer(newTestSignalServer())
	defer sigSrv.Close()

	hostRec := newTestRecorder()
	ctrlRec := newTestRecorder()

	hostEng, err := Start(Config{
		DataDir:    t.TempDir(),
		DeviceName: "Android-Host",
		Platform:   "android",
		ServerURL:  sigSrv.URL,
		LogWriter:  io.Discard,
	}, hostRec)
	if err != nil {
		t.Fatalf("start host engine: %v", err)
	}
	defer hostEng.Close()
	hostEng.SetRoleActive(RoleHost, true)

	ctrlEng, err := Start(Config{
		DataDir:    t.TempDir(),
		DeviceName: "Android-Controller",
		Platform:   "android",
		ServerURL:  sigSrv.URL,
		LogWriter:  io.Discard,
	}, ctrlRec)
	if err != nil {
		t.Fatalf("start controller engine: %v", err)
	}
	defer ctrlEng.Close()

	// Disable STUN queries against public internet so loopback candidates establish instantly.
	for _, eng := range []*Engine{hostEng, ctrlEng} {
		if _, fault := eng.Call(context.Background(), RoleUI, "settings.update", json.RawMessage(`{"stun":[]}`)); fault != nil {
			t.Fatalf("clear stun: %+v", fault)
		}
	}

	// Wait until both engines register and connect to mock signaling.
	hostRec.waitEvent(t, 5*time.Second, func(e testEvent) bool {
		return e.event == "device.status" && e.data["online"] == true
	})
	ctrlRec.waitEvent(t, 5*time.Second, func(e testEvent) bool {
		return e.event == "device.status" && e.data["online"] == true
	})

	// In both mode, a published mixed-case custom code authorizes a session
	// while the generated temporary code is still the one shown to users.
	const customCode = "aBc123"
	if _, fault := hostEng.Call(context.Background(), RoleUI, "settings.update", json.RawMessage(
		`{"pairing_mode":"both","pairing_custom_code":"aBc123"}`)); fault != nil {
		t.Fatalf("save custom code: %+v", fault)
	}
	initialPairing := hostRec.waitEvent(t, 5*time.Second, func(ev testEvent) bool {
		hostEng.mu.Lock()
		registered := hostEng.customPairing.CodeAt(time.Now()) == customCode
		hostEng.mu.Unlock()
		code, _ := ev.data["code"].(string)
		return registered && ev.event == "pairing.updated" && len(code) == 6 && code != customCode
	})
	if _, fault := ctrlEng.Call(context.Background(), RoleUI, "pairing.join", json.RawMessage(`{"code":"abc123"}`)); fault == nil || fault.Code != "PAIR_CODE_INVALID" {
		t.Fatalf("lookup with changed case should fail: %+v", fault)
	}
	joinRes, fault := ctrlEng.Call(context.Background(), RoleUI, "pairing.join", json.RawMessage(fmt.Sprintf(`{"code":%q}`, customCode)))
	if fault != nil {
		t.Fatalf("pairing.join failed: %+v", fault)
	}
	joinMap := joinRes.(map[string]string)
	if joinMap["device_id"] != hostEng.DeviceID() {
		t.Fatalf("pairing.join device_id = %q, want %q", joinMap["device_id"], hostEng.DeviceID())
	}

	// Controller connects to Host with the pairing code (manual approval since auto_accept=false).
	connParams := fmt.Sprintf(`{"device_id":%q,"mode":"control","pairing_code":%q}`, hostEng.DeviceID(), customCode)
	connRes, fault := ctrlEng.Call(context.Background(), RoleUI, "session.connect", json.RawMessage(connParams))
	if fault != nil {
		t.Fatalf("session.connect failed: %+v", fault)
	}
	sessionID := connRes.(map[string]string)["session_id"]
	sessionNum, err := strconv.ParseUint(sessionID, 10, 64)
	if err != nil {
		t.Fatalf("parse session id %q: %v", sessionID, err)
	}

	// Host receives session.incoming
	inc := hostRec.waitEvent(t, 5*time.Second, func(e testEvent) bool {
		return e.role == RoleHost && e.event == "session.incoming" && e.data["session_id"] == sessionID
	})
	if inc.data["from_device_id"] != ctrlEng.DeviceID() || inc.data["from_platform"] != "Android" {
		t.Fatalf("unexpected session.incoming: %+v", inc.data)
	}

	// Host UI approves with view+control -> emits session.approved to host role
	if _, fault := hostEng.Call(context.Background(), RoleUI, "session.accept", json.RawMessage(fmt.Sprintf(`{"session_id":%q,"allow":{"view":true,"control":true}}`, sessionID))); fault != nil {
		t.Fatalf("session.accept failed: %+v", fault)
	}
	hostRec.waitEvent(t, 3*time.Second, func(e testEvent) bool {
		return e.role == RoleHost && e.event == "session.approved" && e.data["session_id"] == sessionID
	})

	// Both sides reach session.state == connected. The controller learns the
	// host's friendly platform through the forwarded peer_platform field; the
	// host-side event must not carry it.
	ctrlConnected := ctrlRec.waitEvent(t, 8*time.Second, func(e testEvent) bool {
		return e.role == RoleUI && e.event == "session.state" && e.data["session_id"] == sessionID && e.data["state"] == "connected"
	})
	if ctrlConnected.data["peer_platform"] != "Android" {
		t.Fatalf("controller peer_platform = %v, want Android", ctrlConnected.data["peer_platform"])
	}
	hostConnected := hostRec.waitEvent(t, 8*time.Second, func(e testEvent) bool {
		return e.role == RoleHost && e.event == "session.state" && e.data["session_id"] == sessionID && e.data["state"] == "connected"
	})
	if _, ok := hostConnected.data["peer_platform"]; ok {
		t.Fatalf("host state event leaked peer_platform: %+v", hostConnected.data)
	}

	// Host sends a valid 30-byte LE protocol.md §2.3 video frame -> Controller receives identical bytes.
	nal := []byte{0x00, 0x00, 0x00, 0x01, 0x65, 0xAA, 0xBB, 0xCC}
	frame := make([]byte, ipc.VideoHeader+len(nal))
	binary.LittleEndian.PutUint64(frame[0:8], sessionNum)
	binary.LittleEndian.PutUint64(frame[8:16], 1)
	frame[16] = ipc.FlagKeyframe | ipc.FlagConfig | (1 << ipc.FlagCodecShift) | ipc.FlagColorBT709
	frame[17] = 0
	binary.LittleEndian.PutUint16(frame[18:20], 1920)
	binary.LittleEndian.PutUint16(frame[20:22], 1080)
	binary.LittleEndian.PutUint64(frame[22:30], 123456)
	copy(frame[30:], nal)

	if !hostEng.SendVideoFrame(frame) {
		t.Fatal("SendVideoFrame returned false")
	}
	select {
	case got := <-ctrlRec.videos:
		if len(got) != len(frame) || string(got) != string(frame) {
			t.Fatalf("video frame mismatch: got len=%d want len=%d", len(got), len(frame))
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for controller video frame")
	}

	// Controller sends key-down input -> Host receives input event.
	keyDownJSON := fmt.Sprintf(`{"session_id":%q,"event":{"kind":"key","code":4,"down":true}}`, sessionID)
	if !ctrlEng.SendInput([]byte(keyDownJSON)) {
		t.Fatal("SendInput returned false")
	}
	select {
	case in := <-hostRec.inputs:
		evMap, _ := in["event"].(map[string]any)
		if in["session_id"] != sessionID || evMap["kind"] != "key" || evMap["code"] != float64(4) || evMap["down"] != true {
			t.Fatalf("unexpected input event on host: %+v", in)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for host input event")
	}

	// Controller sends session.control force_idr -> Host receives session.control.
	if _, fault := ctrlEng.Call(context.Background(), RoleUI, "session.control", json.RawMessage(fmt.Sprintf(`{"session_id":%q,"action":"force_idr"}`, sessionID))); fault != nil {
		t.Fatalf("session.control failed: %+v", fault)
	}
	hostRec.waitEvent(t, 5*time.Second, func(e testEvent) bool {
		return e.role == RoleHost && e.event == "session.control" && e.data["action"] == "force_idr"
	})

	// Closing session must release held key (code 4 -> down:false) on Host and emit closed.
	if _, fault := ctrlEng.Call(context.Background(), "", "session.close", json.RawMessage(fmt.Sprintf(`{"session_id":%q}`, sessionID))); fault != nil {
		t.Fatalf("session.close failed: %+v", fault)
	}
	select {
	case rel := <-hostRec.inputs:
		evMap, _ := rel["event"].(map[string]any)
		if evMap["kind"] != "key" || evMap["code"] != float64(4) || evMap["down"] != false {
			t.Fatalf("expected released key-up on disconnect, got: %+v", rel)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for key release on host disconnect")
	}
	hostRec.waitEvent(t, 5*time.Second, func(e testEvent) bool {
		return e.role == RoleHost && e.event == "session.state" && e.data["session_id"] == sessionID && e.data["state"] == "closed"
	})
	hostRec.waitEvent(t, 5*time.Second, func(e testEvent) bool {
		code, _ := e.data["code"].(string)
		return e.event == "pairing.updated" && len(code) == 6 && code != initialPairing.data["code"] && code != customCode
	})
}

func TestEngineRejectIncomingSession(t *testing.T) {
	sigSrv := httptest.NewServer(newTestSignalServer())
	defer sigSrv.Close()

	hostRec := newTestRecorder()
	ctrlRec := newTestRecorder()

	hostEng, err := Start(Config{
		DataDir:    t.TempDir(),
		DeviceName: "Host-Rej",
		Platform:   "android",
		ServerURL:  sigSrv.URL,
		LogWriter:  io.Discard,
	}, hostRec)
	if err != nil {
		t.Fatal(err)
	}
	defer hostEng.Close()
	// A host that is not serving must refuse offers; this test exercises the
	// rejection path, so mark the host role active first.
	hostEng.SetRoleActive(RoleHost, true)

	ctrlEng, err := Start(Config{
		DataDir:    t.TempDir(),
		DeviceName: "Ctrl-Rej",
		Platform:   "android",
		ServerURL:  sigSrv.URL,
		LogWriter:  io.Discard,
	}, ctrlRec)
	if err != nil {
		t.Fatal(err)
	}
	defer ctrlEng.Close()

	for _, eng := range []*Engine{hostEng, ctrlEng} {
		_, _ = eng.Call(context.Background(), RoleUI, "settings.update", json.RawMessage(`{"stun":[]}`))
	}

	hostRec.waitEvent(t, 5*time.Second, func(e testEvent) bool { return e.event == "device.status" && e.data["online"] == true })
	ctrlRec.waitEvent(t, 5*time.Second, func(e testEvent) bool { return e.event == "device.status" && e.data["online"] == true })

	connRes, fault := ctrlEng.Call(context.Background(), RoleUI, "session.connect", json.RawMessage(fmt.Sprintf(`{"device_id":%q,"mode":"view"}`, hostEng.DeviceID())))
	if fault != nil {
		t.Fatalf("connect failed: %+v", fault)
	}
	sessionID := connRes.(map[string]string)["session_id"]

	hostRec.waitEvent(t, 5*time.Second, func(e testEvent) bool {
		return e.role == RoleHost && e.event == "session.incoming" && e.data["session_id"] == sessionID
	})

	if _, fault := hostEng.Call(context.Background(), RoleUI, "session.reject", json.RawMessage(fmt.Sprintf(`{"session_id":%q,"reason":"busy"}`, sessionID))); fault != nil {
		t.Fatalf("reject failed: %+v", fault)
	}

	ctrlRec.waitEvent(t, 5*time.Second, func(e testEvent) bool {
		return e.role == RoleUI && e.event == "session.state" && e.data["session_id"] == sessionID && e.data["state"] == "failed"
	})
}

// TestEngineCloseFromCallbackDoesNotDeadlock pins Close reentrancy: invoking
// Engine.Close from inside a callback dispatcher goroutine must return instead
// of waiting on itself in bgWG.Wait, while shutdown still completes.
func TestEngineCloseFromCallbackDoesNotDeadlock(t *testing.T) {
	var eng *Engine
	closedInCallback := make(chan struct{})
	var once sync.Once
	cb := CallbackFuncs{
		Event: func(_ string, event string, _ []byte) {
			if event != "network.changed" {
				return
			}
			once.Do(func() {
				eng.Close() // must not block on this dispatcher goroutine
				close(closedInCallback)
			})
		},
	}
	started, err := Start(Config{
		DataDir:       t.TempDir(),
		DisableSignal: true,
		LogLevel:      "error",
		LogWriter:     io.Discard,
	}, cb)
	if err != nil {
		t.Fatalf("start engine: %v", err)
	}
	eng = started
	// Trigger an event so the callback that closes the engine runs on a dispatcher.
	eng.NotifyNetworkChanged()

	select {
	case <-closedInCallback:
	case <-time.After(5 * time.Second):
		t.Fatal("Engine.Close called from a callback deadlocked")
	}
	select {
	case <-eng.closeDone:
	case <-time.After(10 * time.Second):
		t.Fatal("engine resources were not released after a callback-initiated Close")
	}
}

// TestEngineWaitClosedWaitsForInFlightCallback pins the handshake native hosts
// use before releasing callback-owned memory: Close may return while a
// dispatcher is still inside a user callback, but WaitClosed must not return
// until that callback has come back.
func TestEngineWaitClosedWaitsForInFlightCallback(t *testing.T) {
	entered := make(chan struct{})
	release := make(chan struct{})
	var once sync.Once
	cb := CallbackFuncs{
		Event: func(_ string, event string, _ []byte) {
			if event != "network.changed" {
				return
			}
			once.Do(func() {
				close(entered)
				<-release
			})
		},
	}
	eng, err := Start(Config{
		DataDir:       t.TempDir(),
		DisableSignal: true,
		LogLevel:      "error",
		LogWriter:     io.Discard,
	}, cb)
	if err != nil {
		t.Fatalf("start engine: %v", err)
	}
	eng.NotifyNetworkChanged()
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("network.changed callback did not start")
	}

	closeReturned := make(chan struct{})
	go func() {
		eng.Close()
		close(closeReturned)
	}()
	select {
	case <-closeReturned:
	case <-time.After(5 * time.Second):
		t.Fatal("Engine.Close blocked on an in-flight callback")
	}

	waitReturned := make(chan struct{})
	go func() {
		eng.WaitClosed()
		close(waitReturned)
	}()
	select {
	case <-waitReturned:
		t.Fatal("WaitClosed returned while a callback was still running")
	case <-time.After(100 * time.Millisecond):
	}

	close(release)
	select {
	case <-waitReturned:
	case <-time.After(10 * time.Second):
		t.Fatal("WaitClosed did not return after the callback finished")
	}

	// Idempotent after shutdown, and safe on a nil receiver.
	eng.WaitClosed()
	var nilEng *Engine
	nilEng.WaitClosed()
}

// TestEngineDeviceInfoDoesNotExposePairingCustomCode pins D36: the custom
// pairing code is a shared secret and must not be echoed by device.info, even
// though the engine still accepts it via settings.update and matches it.
func TestEngineDeviceInfoDoesNotExposePairingCustomCode(t *testing.T) {
	eng, err := Start(Config{
		DataDir:       t.TempDir(),
		DeviceName:    "Pixel-Test",
		Platform:      "android",
		DisableSignal: true,
		LogWriter:     io.Discard,
	}, newTestRecorder())
	if err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	defer eng.Close()

	const customCode = "aBc123"
	if _, fault := eng.Call(context.Background(), RoleUI, "settings.update", json.RawMessage(
		`{"pairing_mode":"both","pairing_custom_code":"aBc123"}`)); fault != nil {
		t.Fatalf("save custom code: %+v", fault)
	}
	eng.mu.Lock()
	configured := eng.cfg.PairingCustomCode == customCode
	eng.mu.Unlock()
	if !configured {
		t.Fatal("custom pairing code was not applied to the engine config")
	}

	raw := eng.CallJSON(context.Background(), RoleUI, "device.info", []byte(`{}`))
	var env struct {
		OK     bool           `json:"ok"`
		Result map[string]any `json:"result"`
	}
	if err := json.Unmarshal(raw, &env); err != nil || !env.OK {
		t.Fatalf("device.info failed: %s", raw)
	}
	if env.Result["pairing_mode"] != "both" {
		t.Fatalf("device.info pairing_mode = %v, want both", env.Result["pairing_mode"])
	}
	if _, leaked := env.Result["pairing_custom_code"]; leaked {
		t.Fatalf("device.info exposed pairing_custom_code: %s", raw)
	}
	if env.Result["pairing_custom_code_set"] != true {
		t.Fatalf("device.info pairing_custom_code_set = %v, want true for a configured custom code", env.Result["pairing_custom_code_set"])
	}
	if _, fault := eng.Call(context.Background(), RoleUI, "settings.update", json.RawMessage(`{"pairing_custom_code":""}`)); fault != nil {
		t.Fatalf("clear custom code: %+v", fault)
	}
	raw = eng.CallJSON(context.Background(), RoleUI, "device.info", []byte(`{}`))
	env.OK, env.Result = false, nil
	if err := json.Unmarshal(raw, &env); err != nil || !env.OK {
		t.Fatalf("device.info after clearing failed: %s", raw)
	}
	if env.Result["pairing_custom_code_set"] != false {
		t.Fatalf("device.info pairing_custom_code_set = %v, want false after clearing the custom code", env.Result["pairing_custom_code_set"])
	}
}
