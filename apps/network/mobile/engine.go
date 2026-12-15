// Package mobile provides an in-process, platform-neutral facade over
// nyadesk/net for mobile targets (Android / iOS) without OS-specific IPC
// transports (such as Windows named pipes or Unix domain sockets).
//
// A single Engine instance supports both the controller ("ui") and host
// ("host") roles simultaneously inside the mobile application process.
package mobile

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/pairing"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/session"
	"nyadesk/net/internal/signal"
)

const (
	// Version matches the desktop nyadesk-net daemon version.
	Version = "0.3.4"

	// RoleUI is the controller / viewer role.
	RoleUI = ipc.UI
	// RoleHost is the be-controlled host role.
	RoleHost = ipc.Host

	eventQueueCap = 256
	videoQueueCap = 8
	inputQueueCap = 256
	audioQueueCap = 8
)

// Config configures a mobile Engine instance.
type Config struct {
	// DataDir is the writable app-private directory where device.json,
	// settings.json, and peers.json are stored. Required.
	DataDir string `json:"data_dir"`

	// DeviceName is the human-readable name advertised to signaling and peers.
	DeviceName string `json:"device_name,omitempty"`

	// Platform is the OS identifier sent to signaling (e.g. "android").
	// Defaults to runtime.GOOS.
	Platform string `json:"platform,omitempty"`

	// FriendlyPlatform is the display platform sent in session offers
	// (e.g. "Android"). Derived from Platform if omitted.
	FriendlyPlatform string `json:"friendly_platform,omitempty"`

	// ServerURL optionally overrides the stored signaling server URL on startup.
	ServerURL string `json:"server_url,omitempty"`

	// ListenPort is the local UDP port for QUIC/STUN/punching (0 = ephemeral).
	ListenPort int `json:"listen_port,omitempty"`

	// DisableSignal disables background signaling registration and WebSocket
	// connection (intended for offline unit tests).
	DisableSignal bool `json:"disable_signal,omitempty"`

	// SessionPassword is an optional static password required for incoming host
	// sessions.
	SessionPassword string `json:"session_password,omitempty"`

	// LogLevel controls slog verbosity ("debug", "info", "warn", "error").
	// Defaults to "info".
	LogLevel string `json:"log_level,omitempty"`

	// LogWriter optionally overrides slog output destination (defaults to os.Stderr).
	LogWriter io.Writer `json:"-"`
}

// Callbacks receives asynchronous events, incoming video frames (controller),
// and incoming input events (host) from the Engine.
//
// All callbacks are invoked on dedicated background goroutines (never while
// holding Engine or session.Manager locks), so implementations may safely call
// back into Engine methods without deadlocking, including Engine.Close itself:
// a Close issued from inside a callback returns immediately and completes the
// remaining shutdown asynchronously.
type Callbacks interface {
	// OnEvent delivers a protocol.md §2.1 control event.
	// role is "ui", "host", or "" (broadcast to both roles).
	// event is the event name (e.g. "session.state", "session.incoming",
	// "session.approved", "session.permission", "session.stats",
	// "session.net_feedback", "session.control", "pairing.updated",
	// "device.status", "device.online", "network.changed", "error").
	OnEvent(role, event string, dataJSON []byte)

	// OnVideoFrame delivers an incoming video frame for the controller ("ui")
	// role. frame uses protocol.md §2.3 binary format: 30-byte LE header +
	// Annex-B NAL payload.
	OnVideoFrame(frame []byte)

	// OnInputEvent delivers an incoming input event for the host ("host") role.
	// eventJSON uses protocol.md §2.2 JSON format:
	// {"session_id":"...","event":{...}}.
	OnInputEvent(eventJSON []byte)

	// OnAudio delivers one received audio frame for the controller ("ui") role.
	// pcm is s16le interleaved audio; sampleRate is 16000 and channels is 1 for
	// the first version. The slice is only valid for the duration of the call.
	OnAudio(sessionId uint64, pcm []byte, sampleRate int, channels int)

	// OnFileEvent delivers one protocol.md §2.6 file transfer control message
	// for the controller ("ui") role. action is one of file_accept,
	// file_reject, file_done or file_cancel; payloadJSON is the complete
	// session.control object forwarded from the peer. On file_accept the engine
	// has already opened the QUIC file stream and moved to Streaming, so the
	// caller may start SendFileChunk immediately.
	OnFileEvent(sessionId uint64, action string, payloadJSON []byte)
}

// CallbackFuncs is a convenience implementation of Callbacks using function fields.
type CallbackFuncs struct {
	Event      func(role, event string, dataJSON []byte)
	VideoFrame func(frame []byte)
	InputEvent func(eventJSON []byte)
	Audio      func(sessionId uint64, pcm []byte, sampleRate int, channels int)
	FileEvent  func(sessionId uint64, action string, payloadJSON []byte)
}

func (c CallbackFuncs) OnEvent(role, event string, dataJSON []byte) {
	if c.Event != nil {
		c.Event(role, event, dataJSON)
	}
}

func (c CallbackFuncs) OnVideoFrame(frame []byte) {
	if c.VideoFrame != nil {
		c.VideoFrame(frame)
	}
}

func (c CallbackFuncs) OnInputEvent(eventJSON []byte) {
	if c.InputEvent != nil {
		c.InputEvent(eventJSON)
	}
}

func (c CallbackFuncs) OnAudio(sessionId uint64, pcm []byte, sampleRate int, channels int) {
	if c.Audio != nil {
		c.Audio(sessionId, pcm, sampleRate, channels)
	}
}

func (c CallbackFuncs) OnFileEvent(sessionId uint64, action string, payloadJSON []byte) {
	if c.FileEvent != nil {
		c.FileEvent(sessionId, action, payloadJSON)
	}
}

type eventItem struct {
	role  string
	event string
	data  []byte
}

// CallEnvelope is the JSON response envelope returned by CallJSON.
type CallEnvelope struct {
	OK     bool       `json:"ok"`
	Result any        `json:"result,omitempty"`
	Error  *ipc.Fault `json:"error,omitempty"`
}

// Engine runs the full NyaDesk Go network stack in-process for mobile clients.
type Engine struct {
	ctx              context.Context
	cancel           context.CancelFunc
	dir              string
	name             string
	platform         string
	friendlyPlatform string
	id               *device.Identity
	log              *slog.Logger
	enableSignal     bool
	listenPort       int
	cb               Callbacks

	sockets   punch.Sockets
	transport *quicx.Transport
	sessions  atomic.Pointer[session.Manager]

	uiActive   atomic.Bool
	hostActive atomic.Bool

	signalDone         chan struct{}
	reload             chan struct{}
	pairingMaintenance *pairing.Maintenance

	eventOut    chan eventItem
	videoOut    chan []byte
	audioOut    chan []byte
	inputOut    chan []byte
	fileOut     chan fileEvent
	mouseMu     sync.Mutex
	latestMouse []byte
	mouseNotify chan struct{}

	// Controller-side file transfer state machine (protocol.md §2.6). All
	// fields are guarded by fileMu; only one transfer may be active at a time.
	fileMu          sync.Mutex
	fileState       fileSendState
	fileTransferID  string
	fileSessionID   string
	fileSize        uint64
	fileSender      *quicx.FileSender
	activeUISession string

	bgWG      sync.WaitGroup
	closeOnce sync.Once
	closeDone chan struct{}
	// callbackActive counts dispatcher goroutines currently inside a user
	// callback (there are three of them, so a counter is required). Close
	// consults it so a callback may call Close without waiting on its own
	// goroutine in bgWG.Wait.
	callbackActive atomic.Int32

	mu              sync.Mutex
	cfg             config.Settings
	client          *signal.Client
	pins            map[string]map[string]string // signaling origin -> device ID -> pubkey fingerprint
	pairingCode     string
	pairingExpires  int64
	customPairing   signal.Pairing
	pairingRevision uint64
}

// Start creates and starts an in-process NyaDesk network engine.
func Start(cfg Config, cb Callbacks) (*Engine, error) {
	if strings.TrimSpace(cfg.DataDir) == "" {
		return nil, errors.New("data_dir is required")
	}
	if cfg.ListenPort < 0 || cfg.ListenPort > 65535 {
		return nil, errors.New("invalid listen_port")
	}
	if err := os.MkdirAll(cfg.DataDir, 0700); err != nil {
		return nil, fmt.Errorf("create data dir: %w", err)
	}

	level := slog.LevelInfo
	if cfg.LogLevel != "" {
		if err := level.UnmarshalText([]byte(cfg.LogLevel)); err != nil {
			return nil, fmt.Errorf("invalid log_level: %w", err)
		}
	}
	logOut := cfg.LogWriter
	if logOut == nil {
		logOut = os.Stderr
	}
	log := slog.New(slog.NewTextHandler(logOut, &slog.HandlerOptions{Level: level}))
	// Punch/STUN/relay components use the process default when no explicit
	// logger is threaded through; keep them on the engine's configured sink.
	slog.SetDefault(log)

	settings, err := config.Load(cfg.DataDir)
	if err != nil {
		return nil, fmt.Errorf("load settings: %w", err)
	}
	if strings.TrimSpace(cfg.ServerURL) != "" {
		settings.ServerURL = strings.TrimRight(strings.TrimSpace(cfg.ServerURL), "/")
	}
	settings.ServerURL = strings.TrimRight(settings.ServerURL, "/")
	if err := settings.Validate(); err != nil {
		return nil, fmt.Errorf("invalid settings: %w", err)
	}

	name := strings.TrimSpace(cfg.DeviceName)
	if name == "" {
		if h, err := os.Hostname(); err == nil && h != "" {
			name = h
		} else {
			name = "NyaDesk-Mobile"
		}
	}
	platform := strings.TrimSpace(cfg.Platform)
	if platform == "" {
		platform = runtime.GOOS
	}
	friendly := strings.TrimSpace(cfg.FriendlyPlatform)
	if friendly == "" {
		friendly = resolveFriendlyPlatform(platform)
	}

	id, err := device.Load(cfg.DataDir)
	if err != nil {
		return nil, fmt.Errorf("load device identity: %w", err)
	}

	pins := make(map[string]map[string]string)
	if b, err := os.ReadFile(filepath.Join(cfg.DataDir, "peers.json")); err == nil {
		if err := json.Unmarshal(b, &pins); err != nil {
			return nil, fmt.Errorf("load peers.json: %w", err)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("read peers.json: %w", err)
	}
	if pins == nil {
		pins = make(map[string]map[string]string)
	}

	if cb == nil {
		cb = CallbackFuncs{}
	}

	ctx, cancel := context.WithCancel(context.Background())
	e := &Engine{
		ctx:                ctx,
		cancel:             cancel,
		dir:                cfg.DataDir,
		name:               name,
		platform:           platform,
		friendlyPlatform:   friendly,
		id:                 id,
		log:                log,
		enableSignal:       !cfg.DisableSignal,
		listenPort:         cfg.ListenPort,
		cb:                 cb,
		signalDone:         make(chan struct{}),
		reload:             make(chan struct{}, 1),
		pairingMaintenance: pairing.NewMaintenance(),
		eventOut:           make(chan eventItem, eventQueueCap),
		videoOut:           make(chan []byte, videoQueueCap),
		audioOut:           make(chan []byte, audioQueueCap),
		inputOut:           make(chan []byte, inputQueueCap),
		fileOut:            make(chan fileEvent, eventQueueCap),
		mouseNotify:        make(chan struct{}, 1),
		cfg:                settings,
		pins:               pins,
		closeDone:          make(chan struct{}),
	}
	e.uiActive.Store(true)
	e.hostActive.Store(false)

	sockets, err := punch.Open(cfg.ListenPort, log)
	if err != nil {
		cancel()
		return nil, fmt.Errorf("open UDP sockets: %w", err)
	}
	e.sockets = sockets

	transport, err := quicx.New(ctx, sockets, id, log)
	if err != nil {
		cancel()
		sockets.Close()
		return nil, fmt.Errorf("start QUIC transport: %w", err)
	}
	e.transport = transport

	sm := session.New(ctx, sockets, transport, id, e, log, cfg.SessionPassword)
	sm.SetLocalPlatform(e.friendlyPlatform)
	e.sessions.Store(sm)

	// Start dispatcher loops before signaling/sessions so callbacks are ready immediately.
	e.bgWG.Add(5)
	go e.eventDispatchLoop()
	go e.videoDispatchLoop()
	go e.audioDispatchLoop()
	go e.inputDispatchLoop()
	go e.fileDispatchLoop()

	if e.enableSignal {
		// Pre-warm STUN mappings asynchronously so the first connection does not stall.
		sockets.WarmSTUN(ctx, settings.STUN)
		e.bgWG.Add(2)
		go e.pairingLoop()
		go e.watchNetwork()
	}
	go e.signaling()

	log.Info("nyadesk mobile engine ready",
		"device_id", id.ID,
		"platform", platform,
		"udp4", sockets.IPv4 != nil,
		"udp6", sockets.IPv6 != nil,
	)
	return e, nil
}

// Close shuts down signaling, active sessions, QUIC listeners, UDP sockets, and
// callback dispatchers cleanly. Calls are idempotent and safe from any
// goroutine, including a callback: when Close is invoked while a dispatcher is
// running a user callback, it cancels immediately and finishes the remaining
// cleanup asynchronously instead of waiting on itself in bgWG.Wait, so it never
// deadlocks. In that case shutdown continues in the background; closeDone is
// closed once every resource has been released.
//
// Native hosts that own memory referenced by a callback (JNI global refs, C
// user_data) must call WaitClosed after Close and before freeing those
// resources. WaitClosed must not be called from inside a callback.
func (e *Engine) Close() {
	if e == nil {
		return
	}
	e.closeOnce.Do(func() {
		e.cancel()
		if e.callbackActive.Load() > 0 {
			go e.finishClose()
			return
		}
		e.finishClose()
	})
}

// finishClose waits for the background goroutines and releases resources. It
// must run on a goroutine that is not part of bgWG.
func (e *Engine) finishClose() {
	defer close(e.closeDone)
	<-e.signalDone
	if sm := e.sessions.Load(); sm != nil {
		sm.Close()
	}
	if e.transport != nil {
		e.transport.Close()
	}
	e.sockets.Close()
	e.bgWG.Wait()
}

// WaitClosed blocks until a previous Close has finished shutdown and every
// callback has returned. Calling it from inside a callback deadlocks, because
// that callback is itself part of the shutdown the engine is waiting for; the
// native stop entry points are only ever called by the host's own threads.
func (e *Engine) WaitClosed() {
	if e == nil {
		return
	}
	<-e.closeDone
}

// DeviceID returns the local 9-character Base32 device ID.
func (e *Engine) DeviceID() string {
	return e.id.ID
}

// Fingerprint returns the lowercase hex SHA-256 of the local Ed25519 public key.
func (e *Engine) Fingerprint() string {
	return e.id.Fingerprint
}

// DisconnectRole terminates all active sessions belonging to role ("ui" or "host")
// and releases any pressed keys/buttons cleanly.
func (e *Engine) DisconnectRole(role string) {
	if e == nil {
		return
	}
	if sm := e.sessions.Load(); sm != nil {
		sm.Disconnected(role)
	}
}

// NotifyVideoDropped signals that the controller decoder dropped a video frame
// (frame must start with the 30-byte LE protocol.md §2.3 header) so the session
// manager awaits the next IDR and sends a debounced force_idr control request.
func (e *Engine) NotifyVideoDropped(frame []byte) {
	if e == nil || len(frame) < ipc.VideoHeader {
		return
	}
	if sm := e.sessions.Load(); sm != nil {
		sm.VideoDropped(RoleUI, frame)
	}
}

// SetRoleActive updates whether the local "ui" or "host" role is active.
// Used for incoming offer approval policy and background pairing code refresh.
// Deactivating the "host" role also disconnects any active host sessions.
func (e *Engine) SetRoleActive(role string, active bool) {
	switch role {
	case RoleUI:
		e.uiActive.Store(active)
	case RoleHost:
		prev := e.hostActive.Swap(active)
		if prev && !active {
			e.DisconnectRole(RoleHost)
		}
	}
	if active {
		e.mu.Lock()
		client := e.client
		cfg := e.cfg
		e.mu.Unlock()
		if client != nil && client.Connected() && (role == RoleUI || (role == RoleHost && cfg.AutoAccept)) {
			e.pairingMaintenance.Notify(pairing.Check)
		}
	}
}

// NotifyNetworkChanged should be invoked by Android ConnectivityManager when
// the active network changes (Wi-Fi <-> cellular, VPN toggle, IP change).
// It rebinds fresh UDP sockets (including the IPv6 socket) for new sessions,
// invalidates stale STUN mappings, kicks an immediate signaling reconnect, and
// emits a "network.changed" event. Running sessions keep their original path.
func (e *Engine) NotifyNetworkChanged() {
	if e == nil || e.ctx.Err() != nil {
		return
	}
	e.log.Info("network change notified; rebinding UDP sockets and refreshing STUN")
	e.mu.Lock()
	stunServers := append([]string(nil), e.cfg.STUN...)
	preferPhysical := e.cfg.PreferPhysicalUDP
	client := e.client
	e.mu.Unlock()
	if sm := e.sessions.Load(); sm != nil {
		sockets, transport, err := e.openP2P(e.listenPort, preferPhysical)
		if err != nil && e.listenPort != 0 {
			// The retired path still owns the configured port while sessions
			// drain; advertise fresh ephemeral sockets instead of failing.
			e.log.Warn("could not reuse configured UDP port after network change",
				"port", e.listenPort, "error", err)
			sockets, transport, err = e.openP2P(0, preferPhysical)
		}
		if err != nil {
			e.log.Warn("could not rebind UDP sockets after network change", "error", err)
		} else if !sm.ReplaceNetwork(sockets, transport) {
			transport.Close()
			sockets.Close()
		} else {
			e.log.Info("udp sockets rebound after network change",
				"prefer_physical_udp", preferPhysical, "ipv4", sockets.IPv4 != nil, "ipv6", sockets.IPv6 != nil)
		}
		if e.enableSignal {
			sm.RefreshSTUN(stunServers)
		}
	}
	if client != nil {
		client.ReconnectNow()
	}
	e.Event("", "network.changed", map[string]any{"ok": true})
}

// openP2P opens a fresh UDP/QUIC network path for sessions negotiated after a
// network change.
func (e *Engine) openP2P(port int, preferPhysical bool) (punch.Sockets, *quicx.Transport, error) {
	sockets, err := punch.OpenWithOptions(port, punch.OpenOptions{PreferPhysicalUDP: preferPhysical}, e.log)
	if err != nil {
		return punch.Sockets{}, nil, err
	}
	transport, err := quicx.New(e.ctx, sockets, e.id, e.log)
	if err != nil {
		sockets.Close()
		return punch.Sockets{}, nil, err
	}
	return sockets, transport, nil
}

// SendVideoFrame enqueues an encoded video frame from the local Android Host
// (30-byte LE protocol.md §2.3 header + Annex-B NAL) to the matching connected
// host session. Copies frame so the caller may immediately reuse the buffer.
func (e *Engine) SendVideoFrame(frame []byte) bool {
	if e == nil || len(frame) < ipc.VideoHeader || len(frame) >= ipc.MaxFrame {
		return false
	}
	cp := make([]byte, len(frame))
	copy(cp, frame)
	return e.SendVideoFrameOwned(cp)
}

// SendVideoFrameOwned enqueues an encoded video frame taking ownership of frame
// without an extra copy. Callers must not mutate frame after calling this.
func (e *Engine) SendVideoFrameOwned(frame []byte) bool {
	if e == nil || len(frame) < ipc.VideoHeader || len(frame) >= ipc.MaxFrame {
		return false
	}
	sm := e.sessions.Load()
	if sm == nil {
		return false
	}
	sm.Frame(RoleHost, ipc.Video, frame)
	return true
}

// SendInput sends a protocol.md §2.2 input event JSON frame
// (`{"session_id":"...","event":{...}}`) from the local Android Controller
// ("ui") to the remote host.
func (e *Engine) SendInput(eventJSON []byte) bool {
	if e == nil || len(eventJSON) == 0 || len(eventJSON) > ipc.MaxControl {
		return false
	}
	sm := e.sessions.Load()
	if sm == nil {
		return false
	}
	sm.Frame(RoleUI, ipc.Input, eventJSON)
	return true
}

// SendAudioFrame enqueues one audio frame captured by the local Android Host.
// The payload starts with the u64 LE session number followed by a
// protocol.md §2.4 audio frame (u32 LE length + 16-byte header + PCM), exactly
// as carried on the local media IPC connection. The frame is copied, so the
// caller may immediately reuse the buffer.
func (e *Engine) SendAudioFrame(frame []byte) bool {
	if e == nil || len(frame) < ipc.AudioFrameOverhead ||
		len(frame) > ipc.AudioSessionPrefix+4+ipc.MaxAudioFrame {
		return false
	}
	if _, err := quicx.DecodeAudioFrame(frame[ipc.AudioSessionPrefix:]); err != nil {
		return false
	}
	sm := e.sessions.Load()
	if sm == nil {
		return false
	}
	cp := make([]byte, len(frame))
	copy(cp, frame)
	sm.Frame(RoleHost, ipc.Audio, cp)
	return true
}

// CallJSON executes a protocol.md §2.1 RPC method and returns a marshaled
// CallEnvelope (`{"ok":true,"result":...}` or `{"ok":false,"error":{...}}`).
func (e *Engine) CallJSON(ctx context.Context, role, method string, paramsJSON []byte) []byte {
	if ctx == nil {
		ctx = e.ctx
	}
	res, fault := e.Call(ctx, role, method, json.RawMessage(paramsJSON))
	var env CallEnvelope
	if fault != nil {
		env = CallEnvelope{OK: false, Error: fault}
	} else {
		env = CallEnvelope{OK: true, Result: res}
	}
	b, err := json.Marshal(env)
	if err != nil {
		return []byte(`{"ok":false,"error":{"code":"INTERNAL","message":"failed to encode response"}}`)
	}
	return b
}

// Call executes a protocol.md §2.1 control RPC method in-process, matching
// desktop cmd/nyadesk-net/daemon.go semantics.
func (e *Engine) Call(ctx context.Context, role, method string, params json.RawMessage) (any, *ipc.Fault) {
	if e == nil || e.ctx.Err() != nil {
		return nil, &ipc.Fault{Code: "DEVICE_OFFLINE", Message: "engine is stopped"}
	}
	if ctx == nil {
		ctx = e.ctx
	}
	e.mu.Lock()
	client, cfg, pairCode, pairExp, revision := e.client, e.cfg, e.pairingCode, e.pairingExpires, e.pairingRevision
	e.mu.Unlock()

	f := func(code string, err error) (any, *ipc.Fault) {
		return nil, &ipc.Fault{Code: code, Message: err.Error()}
	}
	fail := func(code, message string) (any, *ipc.Fault) { return f(code, errors.New(message)) }
	success := struct{}{}

	switch method {
	case "hello", "device.info":
		if method == "hello" && (role == RoleUI || role == "" || (role == RoleHost && cfg.AutoAccept)) && client != nil && client.Connected() {
			e.pairingMaintenance.Notify(pairing.Check)
		}
		result := map[string]any{
			"device_id":        e.id.ID,
			"name":             e.name,
			"platform":         e.platform,
			"version":          Version,
			"server_connected": client != nil && client.Connected(),
		}
		if method == "device.info" {
			result["server_url"] = cfg.ServerURL
			result["stun"] = cfg.STUN
			result["auto_accept"] = cfg.AutoAccept
			result["allow_control"] = cfg.AllowControl
			result["allow_connections"] = cfg.ConnectionsAllowed()
			result["fps"] = cfg.FPS
			result["bitrate_kbps"] = cfg.BitrateKbps
			result["resolution"] = cfg.Resolution
			result["codec"] = cfg.Codec
			result["allow_insecure_http"] = cfg.AllowInsecureHTTP
			result["prefer_physical_udp"] = cfg.PreferPhysicalUDP
			result["enable_relay"] = cfg.RelayEnabled()
			result["relay_url"] = cfg.RelayURL
			// Never echo the credential; surface enough for the UI to warn before a
			// dial would be refused.
			result["relay_token_configured"] = cfg.RelayToken != ""
			result["relay_cross_origin"] = cfg.RelayCrossOrigin()
			result["pairing_code"] = pairCode
			result["pairing_expires_at"] = pairExp
			result["pairing_refresh"] = cfg.PairingRefresh
			result["pairing_mode"] = cfg.PairingMode
			// Non-secret presence flag aligned with cmd/nyadesk-net/rpc.go (D36):
			// the UI can tell a custom code is configured without echoing it.
			result["pairing_custom_code_set"] = cfg.PairingCustomCode != ""
		}
		return result, nil

	case "settings.update":
		if err := e.updateSettings(params); err != nil {
			return f("NOT_SUPPORTED", err)
		}
		return success, nil

	case "pairing.create":
		if client == nil || !client.Connected() {
			return fail("DEVICE_OFFLINE", "signaling is disconnected")
		}
		req := pairing.PolicyFor(cfg).NewRequest()
		result, err := client.CreatePairingOpts(ctx, req)
		if err != nil {
			return f(signal.ErrorCode(err), err)
		}
		if !e.storePairing(client, revision, result) {
			return fail("SIGNAL_REJECTED", "pairing settings changed during the request")
		}
		e.pairingMaintenance.Notify(pairing.Check)
		return result, nil

	case "pairing.join":
		if client == nil || !client.Connected() {
			return fail("DEVICE_OFFLINE", "signaling is disconnected")
		}
		var p struct {
			Code string `json:"code"`
		}
		if json.Unmarshal(params, &p) != nil || !config.ValidPairingCode(p.Code) {
			return fail("PAIR_CODE_INVALID", "expected six ASCII letters or digits in the pairing code")
		}
		peer, err := client.LookupPairing(ctx, p.Code)
		if err != nil {
			return f(signal.ErrorCode(err), err)
		}
		if err := e.savePeer(cfg.ServerURL, peer); err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		return map[string]string{"device_id": peer.DeviceID, "fingerprint": peer.Fingerprint}, nil

	case "session.connect":
		if role != "" && role != RoleUI {
			return fail("PERMISSION_DENIED", "session.connect requires ui role")
		}
		if client == nil || !client.Connected() {
			return fail("DEVICE_OFFLINE", "signaling is disconnected")
		}
		var p struct {
			ID          string   `json:"device_id"`
			Password    string   `json:"password"`
			Mode        string   `json:"mode"`
			PairingCode string   `json:"pairing_code"`
			VideoCodecs []string `json:"video_codecs"`
		}
		if json.Unmarshal(params, &p) != nil || (p.Mode != "view" && p.Mode != "control") || !device.ValidID(p.ID) || p.ID == e.id.ID || len(p.Password) > 1024 || len(p.PairingCode) > 64 {
			return fail("SIGNAL_REJECTED", "invalid peer, password length or mode")
		}
		// The controller declares what it can decode once per connect (iOS ships
		// H.264 only). Without this the offer carries no decoder list and an
		// encoder may keep sending a codec the viewer cannot render.
		codecs, codecErr := normalizeDecoderCodecs(p.VideoCodecs)
		if codecErr != nil {
			return fail("SIGNAL_REJECTED", codecErr.Error())
		}
		p.PairingCode = strings.TrimSpace(p.PairingCode)
		e.mu.Lock()
		defer e.mu.Unlock()
		if e.client != client {
			return fail("SIGNAL_REJECTED", "signaling server is changing")
		}
		sm := e.sessions.Load()
		if sm == nil {
			return fail("SIGNAL_REJECTED", "session manager is starting")
		}
		id, err := sm.Start(client, p.ID, e.pins[cfg.ServerURL][p.ID], p.Password, p.Mode, p.PairingCode, e.name, e.friendlyPlatform, cfg.STUN, session.StartOption{
			RelayEnabled: cfg.RelayEnabled(),
			RelayURL:     cfg.EffectiveRelayURL(),
			VideoCodecs:  codecs,
		})
		if err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		// File transfer methods carry no session id: they act on the most
		// recently started controller session.
		e.setActiveUISession(id)
		return map[string]string{"session_id": id}, nil

	case "session.accept", "session.reject", "session.close":
		sm := e.sessions.Load()
		if sm == nil {
			return fail("SIGNAL_REJECTED", "session manager is starting")
		}
		var p struct {
			ID     string           `json:"session_id"`
			Allow  quicx.Permission `json:"allow"`
			Reason string           `json:"reason"`
		}
		if json.Unmarshal(params, &p) != nil || p.ID == "" || len(p.Reason) > 512 {
			return fail("SIGNAL_REJECTED", "invalid session parameters")
		}
		var err error
		switch method {
		case "session.accept":
			if role != "" && role != RoleHost && role != RoleUI {
				return fail("PERMISSION_DENIED", "session.accept requires host or ui role")
			}
			err = sm.Accept(p.ID, p.Allow)
			if err == nil && (role == RoleUI || role == "") {
				e.Event(RoleHost, "session.approved", map[string]any{
					"session_id": p.ID,
					"allow":      p.Allow,
				})
			}
		case "session.reject":
			if role != "" && role != RoleHost && role != RoleUI {
				return fail("PERMISSION_DENIED", "session.reject requires host or ui role")
			}
			if p.Reason == "" {
				p.Reason = "local host rejected the session"
			}
			err = sm.Reject(p.ID, p.Reason)
		default:
			if role == "" {
				err = sm.CloseSession(RoleUI, p.ID)
				if err != nil {
					err = sm.CloseSession(RoleHost, p.ID)
				}
			} else {
				err = sm.CloseSession(role, p.ID)
			}
		}
		if err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		return success, nil

	case "session.control":
		sm := e.sessions.Load()
		if sm == nil {
			return fail("SIGNAL_REJECTED", "session manager is starting")
		}
		var p struct {
			ID string `json:"session_id"`
		}
		if json.Unmarshal(params, &p) != nil || p.ID == "" {
			return fail("SIGNAL_REJECTED", "missing session_id for session.control")
		}
		var err error
		if role == "" {
			err = sm.SendControl(RoleUI, p.ID, params)
			if err != nil {
				err = sm.SendControl(RoleHost, p.ID, params)
			}
		} else {
			err = sm.SendControl(role, p.ID, params)
		}
		if err != nil {
			return f("SIGNAL_REJECTED", err)
		}
		return success, nil

	case "network.changed":
		e.NotifyNetworkChanged()
		return success, nil

	default:
		return fail("NOT_SUPPORTED", "unknown RPC method")
	}
}

// Event implements session.Sink.
func (e *Engine) Event(role, name string, data any) {
	b, err := json.Marshal(data)
	if err != nil {
		return
	}
	e.handleSessionEvent(role, name, data, b)
	select {
	case e.eventOut <- eventItem{role: role, event: name, data: b}:
	case <-e.ctx.Done():
	default:
		e.log.Warn("mobile event queue full; dropping event", "role", role, "event", name)
	}
}

func (e *Engine) IncomingSessionEnded() {
	e.pairingMaintenance.Notify(pairing.SessionEnded)
}

// Broadcast implements session.Sink.
func (e *Engine) Broadcast(role string, kind byte, data []byte) {
	switch {
	case role == RoleUI && kind == ipc.Video:
		select {
		case e.videoOut <- data:
		case <-e.ctx.Done():
		default:
			if sm := e.sessions.Load(); sm != nil {
				sm.VideoDropped(RoleUI, data)
			}
		}
	case role == RoleUI && kind == ipc.Audio:
		select {
		case e.audioOut <- data:
		case <-e.ctx.Done():
		default:
			// Audio is lossy by contract: a slow callback drops frames, never blocks.
			e.log.Debug("mobile audio queue full; dropping audio frame")
		}
	case role == RoleHost && kind == ipc.Input:
		select {
		case e.inputOut <- data:
		case <-e.ctx.Done():
		default:
			e.log.Warn("mobile host input queue full; dropping input event")
		}
	}
}

// BroadcastCoalesced implements session.CoalescedSink for latest-wins mouse_move delivery.
func (e *Engine) BroadcastCoalesced(role string, kind byte, data []byte) {
	if role != RoleHost || kind != ipc.Input {
		e.Broadcast(role, kind, data)
		return
	}
	e.mouseMu.Lock()
	e.latestMouse = data
	e.mouseMu.Unlock()
	select {
	case e.mouseNotify <- struct{}{}:
	default:
	}
}

func (e *Engine) eventDispatchLoop() {
	defer e.bgWG.Done()
	for {
		select {
		case <-e.ctx.Done():
			return
		case ev := <-e.eventOut:
			if e.ctx.Err() != nil {
				return
			}
			e.invokeCallback(func() { e.cb.OnEvent(ev.role, ev.event, ev.data) })
		}
	}
}

// invokeCallback marks a user callback as in flight so Engine.Close called from
// inside it cannot deadlock on bgWG.Wait.
func (e *Engine) invokeCallback(call func()) {
	e.callbackActive.Add(1)
	defer e.callbackActive.Add(-1)
	call()
}

func (e *Engine) videoDispatchLoop() {
	defer e.bgWG.Done()
	for {
		select {
		case <-e.ctx.Done():
			return
		case frame := <-e.videoOut:
			if e.ctx.Err() != nil {
				return
			}
			e.invokeCallback(func() { e.cb.OnVideoFrame(frame) })
		}
	}
}

// audioDispatchLoop hands received audio to the controller callback. Payloads
// are `u64 LE session number + QUIC audio frame` as broadcast by the manager.
func (e *Engine) audioDispatchLoop() {
	defer e.bgWG.Done()
	for {
		select {
		case <-e.ctx.Done():
			return
		case payload := <-e.audioOut:
			if e.ctx.Err() != nil {
				return
			}
			e.dispatchAudio(payload)
		}
	}
}

func (e *Engine) dispatchAudio(payload []byte) {
	if len(payload) < ipc.AudioFrameOverhead {
		return
	}
	sessionID := binary.LittleEndian.Uint64(payload[:ipc.AudioSessionPrefix])
	f, err := quicx.DecodeAudioFrame(payload[ipc.AudioSessionPrefix:])
	if err != nil || f.Format != ipc.AudioFormatS16LE {
		return
	}
	e.invokeCallback(func() {
		e.cb.OnAudio(sessionID, f.PCM, int(f.SampleRate), int(f.Channels))
	})
}

func (e *Engine) inputDispatchLoop() {
	defer e.bgWG.Done()
	takeMouse := func() []byte {
		e.mouseMu.Lock()
		m := e.latestMouse
		e.latestMouse = nil
		e.mouseMu.Unlock()
		return m
	}
	for {
		// Prioritize critical input events (key/mouse_button/wheel/key_text) ahead of coalesced mouse_move.
		select {
		case <-e.ctx.Done():
			return
		case data := <-e.inputOut:
			if e.ctx.Err() != nil {
				return
			}
			e.invokeCallback(func() { e.cb.OnInputEvent(data) })
			continue
		default:
		}
		select {
		case <-e.ctx.Done():
			return
		case data := <-e.inputOut:
			if e.ctx.Err() != nil {
				return
			}
			e.invokeCallback(func() { e.cb.OnInputEvent(data) })
		case <-e.mouseNotify:
			if m := takeMouse(); m != nil {
				if e.ctx.Err() != nil {
					return
				}
				e.invokeCallback(func() { e.cb.OnInputEvent(m) })
			}
		}
	}
}

func (e *Engine) pairingLoop() {
	defer e.bgWG.Done()
	e.pairingMaintenance.Run(e.ctx, e.log, e.maintenanceSnapshot, e.storeMaintainedPairing)
}

func (e *Engine) maintenanceSnapshot() pairing.Snapshot {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.client == nil || !e.client.Connected() {
		return pairing.Snapshot{}
	}
	return pairing.Snapshot{
		Client: e.client, Revision: e.pairingRevision, Policy: pairing.PolicyFor(e.cfg),
		Primary: signal.Pairing{Code: e.pairingCode, ExpiresAt: e.pairingExpires}, Custom: e.customPairing,
		Needed: e.uiActive.Load() || (e.hostActive.Load() && e.cfg.AutoAccept),
	}
}

func (e *Engine) storePairing(client *signal.Client, revision uint64, res signal.Pairing) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.client != client || e.pairingRevision != revision {
		return false
	}
	e.pairingCode, e.pairingExpires = res.Code, res.ExpiresAt
	e.Event(RoleUI, "pairing.updated", res)
	return true
}

func (e *Engine) storeMaintainedPairing(s pairing.Snapshot, res signal.Pairing, secondary bool) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.client != s.Client || e.pairingRevision != s.Revision {
		return false
	}
	if secondary {
		e.customPairing = res
	} else {
		if e.pairingCode != s.Primary.Code || e.pairingExpires != s.Primary.ExpiresAt {
			return false
		}
		e.pairingCode, e.pairingExpires = res.Code, res.ExpiresAt
		e.Event(RoleUI, "pairing.updated", res)
	}
	return true
}

func (e *Engine) watchNetwork() {
	defer e.bgWG.Done()
	snapshot := func() string {
		addrs, err := net.InterfaceAddrs()
		if err != nil {
			return ""
		}
		out := make([]string, 0, len(addrs))
		for _, addr := range addrs {
			s := addr.String()
			if strings.HasPrefix(s, "127.") || strings.HasPrefix(s, "::1/") || strings.HasPrefix(s, "fe80:") {
				continue
			}
			out = append(out, s)
		}
		slices.Sort(out)
		return strings.Join(out, ",")
	}
	prev := snapshot()
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-ticker.C:
			cur := snapshot()
			if cur != "" && cur != prev {
				prev = cur
				e.NotifyNetworkChanged()
			}
		}
	}
}

func (e *Engine) signaling() {
	defer close(e.signalDone)
	if !e.enableSignal {
		return
	}
	for e.ctx.Err() == nil {
		e.mu.Lock()
		server := e.cfg.ServerURL
		relayToken := e.cfg.RelayToken
		client := signal.New(server, e.id, e.log)
		// The relay credential never widens to the signaling origin; DialRelay only
		// uses it for relays on another origin.
		client.SetRelayToken(relayToken)
		e.client = client
		e.mu.Unlock()
		ctx, cancel := context.WithCancel(e.ctx)
		done := make(chan struct{})
		go func() {
			defer close(done)
			client.Run(ctx, e.name, e.platform, func(msg signal.Message) {
				e.onSignal(client, server, msg)
			}, func(online bool, err error) {
				errText := ""
				if online {
					e.log.Info("signaling ready", "device_id", e.id.ID)
					e.pairingMaintenance.Notify(pairing.Check)
				} else {
					if err != nil {
						errText = err.Error()
					}
					e.log.Warn("signaling disconnected", "error", err)
				}
				e.Event("", "device.status", map[string]any{
					"online": online,
					"error":  errText,
				})
			})
		}()
	wait:
		for {
			select {
			case <-e.ctx.Done():
				break wait
			case <-e.reload:
				e.mu.Lock()
				changed := e.client != client
				e.mu.Unlock()
				if changed {
					break wait
				}
			}
		}
		cancel()
		<-done
	}
}

func (e *Engine) onSignal(client *signal.Client, server string, msg signal.Message) {
	e.mu.Lock()
	if e.cfg.ServerURL != server || e.client != client {
		e.mu.Unlock()
		return
	}
	knownPin := e.pins[server][msg.From]
	cfg := e.cfg
	now := time.Now()
	primary := signal.Pairing{Code: e.pairingCode, ExpiresAt: e.pairingExpires}
	custom := e.customPairing
	e.mu.Unlock()
	switch msg.Type {
	case "signal":
		if msg.Payload != nil {
			if sm := e.sessions.Load(); sm != nil {
				sm.Signal(client, msg.From, *msg.Payload, knownPin, cfg.STUN, session.Policy{
					AutoAccept:              cfg.AutoAccept,
					AllowControl:            cfg.AllowControl,
					FPS:                     cfg.FPS,
					BitrateKbps:             cfg.BitrateKbps,
					Resolution:              cfg.Resolution,
					Codec:                   cfg.Codec,
					ActivePairingCode:       primary.CodeAt(now),
					ActiveCustomPairingCode: custom.CodeAt(now),
					UIOnline:                e.uiActive.Load(),
					// Mirror the desktop daemon's gate: with no local host role
					// running, an incoming offer must be rejected instead of
					// waiting for an approval that can never arrive.
					HostUnavailable: !e.hostActive.Load(),
					RelayEnabled:    cfg.RelayEnabled(),
					RelayURL:        cfg.EffectiveRelayURL(),
				})
			}
		}
	case "peer_online":
		if msg.Online == nil || !device.ValidID(msg.DeviceID) {
			return
		}
		e.Event("", "device.online", struct {
			DeviceID string `json:"device_id"`
			Online   bool   `json:"online"`
		}{msg.DeviceID, *msg.Online})
		if !*msg.Online {
			if sm := e.sessions.Load(); sm != nil {
				sm.Offline(msg.DeviceID)
			}
		}
	case "error":
		e.Event("", "error", &ipc.Fault{Code: msg.Code, Message: msg.Message})
	}
}

func (e *Engine) savePeer(server string, p signal.Peer) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.cfg.ServerURL != server {
		return errors.New("signaling server changed during pairing")
	}
	if e.pins[server] == nil {
		e.pins[server] = make(map[string]string)
	}
	old := e.pins[server][p.DeviceID]
	e.pins[server][p.DeviceID] = p.Fingerprint
	if err := config.WriteJSON(filepath.Join(e.dir, "peers.json"), e.pins); err != nil {
		if old == "" {
			delete(e.pins[server], p.DeviceID)
		} else {
			e.pins[server][p.DeviceID] = old
		}
		return err
	}
	return nil
}

func (e *Engine) updateSettings(params json.RawMessage) error {
	var p struct {
		Server            *string   `json:"server_url"`
		STUN              *[]string `json:"stun"`
		AutoAccept        *bool     `json:"auto_accept"`
		AllowControl      *bool     `json:"allow_control"`
		AllowConnections  *bool     `json:"allow_connections"`
		FPS               *int      `json:"fps"`
		BitrateKbps       *int      `json:"bitrate_kbps"`
		Resolution        *string   `json:"resolution"`
		Codec             *string   `json:"codec"`
		AllowInsecureHTTP *bool     `json:"allow_insecure_http"`
		PreferPhysicalUDP *bool     `json:"prefer_physical_udp"`
		EnableRelay       *bool     `json:"enable_relay"`
		RelayURL          *string   `json:"relay_url"`
		RelayToken        *string   `json:"relay_token"`
		PairingRefresh    *string   `json:"pairing_refresh"`
		PairingMode       *string   `json:"pairing_mode"`
		PairingCustomCode *string   `json:"pairing_custom_code"`
	}
	if err := json.Unmarshal(params, &p); err != nil {
		return err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	next := e.cfg
	if p.Server != nil {
		next.ServerURL = strings.TrimRight(*p.Server, "/")
	}
	if p.STUN != nil {
		next.STUN = *p.STUN
	}
	if p.AutoAccept != nil {
		next.AutoAccept = *p.AutoAccept
	}
	if p.AllowControl != nil {
		next.AllowControl = *p.AllowControl
	}
	if p.AllowConnections != nil {
		v := *p.AllowConnections
		next.AllowConnections = &v
	}
	if p.FPS != nil {
		next.FPS = *p.FPS
	}
	if p.BitrateKbps != nil {
		next.BitrateKbps = *p.BitrateKbps
	}
	if p.Resolution != nil {
		next.Resolution = *p.Resolution
	}
	if p.Codec != nil {
		next.Codec = *p.Codec
	}
	if p.AllowInsecureHTTP != nil {
		next.AllowInsecureHTTP = *p.AllowInsecureHTTP
	}
	if p.PreferPhysicalUDP != nil {
		next.PreferPhysicalUDP = *p.PreferPhysicalUDP
	}
	if p.EnableRelay != nil {
		v := *p.EnableRelay
		next.EnableRelay = &v
	}
	if p.RelayURL != nil {
		next.RelayURL = strings.TrimRight(*p.RelayURL, "/")
	}
	if p.RelayToken != nil {
		next.RelayToken = strings.TrimSpace(*p.RelayToken)
	}
	if p.PairingRefresh != nil {
		next.PairingRefresh = *p.PairingRefresh
	}
	if p.PairingMode != nil {
		next.PairingMode = *p.PairingMode
	}
	if p.PairingCustomCode != nil {
		next.PairingCustomCode = strings.TrimSpace(*p.PairingCustomCode)
	}
	if err := next.Save(e.dir); err != nil {
		return err
	}
	changed := next.ServerURL != e.cfg.ServerURL
	codesChanged := next.PairingMode != e.cfg.PairingMode || next.PairingCustomCode != e.cfg.PairingCustomCode
	pairingChanged := codesChanged || next.PairingRefresh != e.cfg.PairingRefresh
	e.cfg = next
	if e.client != nil {
		// Apply a changed relay credential to the live signaling client so the next
		// relay dial uses it without forcing a reconnect.
		e.client.SetRelayToken(next.RelayToken)
	}
	if pairingChanged || changed {
		e.pairingRevision++
	}
	if codesChanged || changed {
		// Do not keep accepting an old secret while the replacement is registered.
		e.pairingCode, e.pairingExpires = "", 0
		e.customPairing = signal.Pairing{}
		e.Event(RoleUI, "pairing.updated", signal.Pairing{})
	}
	if changed {
		e.client = nil
		select {
		case e.reload <- struct{}{}:
		default:
		}
	}
	if pairingChanged {
		e.pairingMaintenance.Notify(pairing.PolicyChanged)
	}
	return nil
}

// normalizeDecoderCodecs validates the decoder capability a controller declares
// on session.connect. An empty list keeps the legacy behaviour (H.264 baseline).
// H.264 must stay available because the encoder falls back to it whenever the
// richer codec cannot start on the host.
func normalizeDecoderCodecs(raw []string) ([]string, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	if len(raw) > 8 {
		return nil, errors.New("at most 8 video codecs can be declared")
	}
	out := make([]string, 0, len(raw))
	for _, value := range raw {
		switch name := strings.ToLower(strings.TrimSpace(value)); name {
		case "", "h264", "hevc":
			if name != "" && !slices.Contains(out, name) {
				out = append(out, name)
			}
		default:
			return nil, fmt.Errorf("unsupported video codec %q", name)
		}
	}
	if !slices.Contains(out, "h264") {
		return nil, errors.New("declared video codecs must include h264")
	}
	return out, nil
}

func resolveFriendlyPlatform(platform string) string {
	switch strings.ToLower(platform) {
	case "android":
		return "Android"
	case "ios":
		return "iOS"
	case "windows":
		return "Windows"
	case "darwin":
		return "macOS"
	case "linux":
		return "Linux"
	default:
		return platform
	}
}
