package session

import (
	"crypto/subtle"
	"errors"
	"net"
	"net/netip"
	"runtime"
	"slices"
	"unicode/utf8"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

// Limits for peer-controlled text placed in outbound IPC events. They keep a
// single event far below the 64 KiB control frame budget (see ipc.maxEventFrame)
// even after JSON escaping, so a hostile peer cannot close the UI pipe.
const (
	maxEventName   = 128 // from_name / from_platform / from_public_ip
	maxEventReason = 512 // reject reasons embedded in session state errors
)

// eventText truncates s to at most max bytes without splitting a UTF-8
// sequence, so an oversized peer string degrades instead of overflowing.
func eventText(s string, max int) string {
	if len(s) <= max {
		return s
	}
	cut := max
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}

// StartOption configures optional parameters such as relay fallback for Start.
type StartOption struct {
	RequestID    string
	RelayEnabled bool
	RelayURL     string
	VideoCodecs  []string // codecs the controller can decode
}

const (
	codecH264 = "h264"
	codecHEVC = "hevc"
)

// A missing list uses the legacy H.264 baseline. An explicit list must
// include H.264 so an encoder can fall back to it when HEVC cannot start.
func intersectVideoCodecs(peer []string, allowHEVC bool) []string {
	if peer != nil && !slices.Contains(peer, codecH264) {
		return nil
	}
	if allowHEVC && slices.Contains(peer, codecHEVC) {
		return []string{codecH264, codecHEVC}
	}
	return []string{codecH264}
}

func (m *Manager) Start(s Signaler, peer, pin, password, mode, pairingCode, fromName, fromPlatform string, stun []string, opts ...StartOption) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	number, id := newID()
	relayEnabled := true
	relayURL := ""
	requestID := ""
	var decoderCodecs []string
	if len(opts) > 0 {
		requestID = opts[0].RequestID
		relayEnabled = opts[0].RelayEnabled
		relayURL = opts[0].RelayURL
		decoderCodecs = opts[0].VideoCodecs
	}
	codecs := intersectVideoCodecs(decoderCodecs, true)
	if codecs == nil {
		return "", errors.New("controller must support H.264 video")
	}
	e := &entry{
		id:           id,
		number:       number,
		requestID:    requestID,
		role:         ipc.UI,
		peer:         peer,
		devicePin:    pin,
		password:     password,
		pairingCode:  pairingCode,
		fromName:     fromName,
		fromPlatform: fromPlatform,
		videoCodecs:  codecs,
		viewOnly:     mode == "view",
		relayEnabled: relayEnabled,
		relayURL:     relayURL,
		signaler:     s,
		stun:         stun,
	}
	if err := m.add(e); err != nil {
		return "", err
	}
	m.runNegotiation(e, func() { m.offer(e) })
	return id, nil
}

// Policy is the local acceptance policy forwarded to the host with each offer.
type Policy struct {
	AutoAccept              bool
	AllowControl            bool
	FPS                     int
	BitrateKbps             int
	Resolution              string
	Codec                   string
	ActivePairingCode       string
	ActiveCustomPairingCode string
	UIOnline                bool
	HostUnavailable         bool // desktop daemon has no local host to handle an incoming offer
	RequireDesktopAuth      bool // this host must wait for app and native desktop consent
	DisallowIncoming        bool // settings allow_connections is off: reject new offers
	RelayEnabled            bool
	RelayURL                string
}

func (p Policy) matchesPairingCode(code string) bool {
	if code == "" {
		return false
	}
	primary := subtle.ConstantTimeCompare([]byte(code), []byte(p.ActivePairingCode))
	custom := subtle.ConstantTimeCompare([]byte(code), []byte(p.ActiveCustomPairingCode))
	return primary|custom == 1
}

func (m *Manager) Signal(s Signaler, from string, p signal.Payload, knownPin string, stun []string, policy Policy) {
	number, ok := parseID(p.SessionID)
	if !ok || !device.ValidID(from) || from == m.id.ID {
		m.log.Debug("signal ignored", "kind", p.Kind, "session_id", p.SessionID, "from", from,
			"reason", "invalid session id, peer id, or self-addressed signal")
		return
	}
	count := len(p.Candidates)
	if p.Candidate != nil {
		count++
	}
	summary := candidateSummary(p.Candidates)
	if p.Candidate != nil {
		summary = p.Candidate.Type + "/" + p.Candidate.Family + "=" + p.Candidate.Addr
	}
	attrs := []any{"kind", p.Kind, "session_id", p.SessionID, "peer", from, "candidates", count,
		"summary", summary, "pairing_code", p.PairingCode != ""}
	if p.Kind == "reject" {
		attrs = append(attrs, "reason_text", p.Reason)
	}
	if p.Kind == "offer" {
		m.log.Info("signal received", attrs...)
	} else {
		m.log.Debug("signal received", attrs...)
	}
	if reason := m.handleSignal(s, from, number, p, knownPin, stun, policy); reason != "" {
		m.log.Warn("signal rejected", "kind", p.Kind, "session_id", p.SessionID, "peer", from,
			"reason", reason)
		_ = s.Send(m.ctx, from, signal.Payload{Kind: "reject", SessionID: p.SessionID, Reason: reason})
	}
}

func (m *Manager) handleSignal(s Signaler, from string, number uint64, p signal.Payload, knownPin string, stun []string, policy Policy) string {
	m.mu.Lock()
	defer m.mu.Unlock()
	e := m.sessions[p.SessionID]
	if e != nil && (e.peer != from || e.signaler != s) {
		return ""
	}
	switch p.Kind {
	case "offer":
		if e != nil {
			m.log.Debug("duplicate offer ignored", "session_id", p.SessionID, "peer", from)
			return ""
		}
		if policy.HostUnavailable {
			return "对方的被控端未运行，无法接收远程协助"
		}
		if policy.DisallowIncoming {
			return "对方已关闭允许远程协助"
		}
		if !device.ValidFingerprint(p.CertFingerprint) {
			m.log.Warn("offer rejected", "session_id", p.SessionID, "peer", from,
				"reason", "invalid certificate fingerprint")
			m.sink.Event(ipc.Host, "error", fault(IdentityMismatch, quicx.ErrPeerIdentity))
			return ""
		}
		var autoAccept, requiresApproval, hasPairingCode bool
		if p.PairingCode != "" {
			if !policy.matchesPairingCode(p.PairingCode) {
				return "配对码无效或已过期"
			}
			// A correct one-time pairing code is the authorisation. Asking the
			// local user to approve again would make the code pointless, so the
			// code path accepts on its own and only the platform-level desktop
			// consent below is still able to force a prompt.
			hasPairingCode = true
			autoAccept = true
			requiresApproval = false
		} else {
			if policy.UIOnline == false {
				return "需要被控端确认，但对方未开启桌面端界面"
			}
			hasPairingCode = false
			autoAccept = false
			requiresApproval = true
		}
		// Platforms that normally insist on a native desktop consent cannot tell
		// a human from a script, so they fall back to the pairing code. Reading
		// that code off this machine's own screen is the same proof of presence
		// the consent prompt was asking for, and asking for both makes the code
		// pointless.
		if policy.RequireDesktopAuth && !hasPairingCode {
			if !policy.UIOnline {
				return "需要本机确认桌面共享，但对方未开启桌面端界面"
			}
			autoAccept, requiresApproval = false, true
		}
		// Windows and Android hosts can try a hardware HEVC encoder. H.264
		// remains available if the hardware initialization fails at the actual
		// capture size.
		codecs := intersectVideoCodecs(p.VideoCodecs, runtime.GOOS == "windows" || runtime.GOOS == "android")
		if codecs == nil {
			return "对方不支持 H.264 视频编码"
		}
		codec := codecH264
		if policy.Codec == codecHEVC && slices.Contains(codecs, codecHEVC) {
			codec = codecHEVC
		}
		m.log.Info("offer accepted for negotiation", "session_id", p.SessionID, "peer", from,
			"from_name", p.FromName, "from_platform", p.FromPlatform,
			"from_public_ip", p.FromPublicIP, "auto_accept", autoAccept,
			"requires_approval", requiresApproval, "has_pairing_code", hasPairingCode,
			"relay_enabled", policy.RelayEnabled, "allow_control", policy.AllowControl)
		e = &entry{
			id:             p.SessionID,
			number:         number,
			role:           ipc.Host,
			peer:           from,
			devicePin:      knownPin,
			certPin:        p.CertFingerprint,
			initial:        p.Candidates,
			videoCodecs:    codecs,
			signaler:       s,
			stun:           stun,
			uiNotified:     requiresApproval,
			desktopAuth:    policy.RequireDesktopAuth,
			desktopControl: policy.AllowControl,
			relayEnabled:   policy.RelayEnabled,
			relayURL:       policy.RelayURL,
		}
		if err := m.add(e); err != nil {
			return ""
		}
		// Peer-supplied metadata is displayed by both local frontends and must
		// stay inside the IPC event budget.
		fromName := eventText(p.FromName, maxEventName)
		fromPlatform := eventText(p.FromPlatform, maxEventName)
		fromPublicIP := eventText(p.FromPublicIP, maxEventName)
		m.sink.Event(ipc.Host, "session.incoming", map[string]any{
			"session_id":        e.id,
			"from_device_id":    from,
			"from_name":         fromName,
			"from_platform":     fromPlatform,
			"from_public_ip":    fromPublicIP,
			"fingerprint":       p.CertFingerprint,
			"auto_accept":       autoAccept,
			"requires_approval": requiresApproval,
			"has_pairing_code":  hasPairingCode,
			"allow_control":     policy.AllowControl,
			"fps":               policy.FPS,
			"bitrate_kbps":      policy.BitrateKbps,
			"resolution":        policy.Resolution,
			"codec":             codec,
			"video_codecs":      codecs,
		})
		if requiresApproval {
			m.sink.Event(ipc.UI, "session.incoming", map[string]any{
				"session_id":        e.id,
				"from_device_id":    from,
				"from_name":         fromName,
				"from_platform":     fromPlatform,
				"from_public_ip":    fromPublicIP,
				"fingerprint":       p.CertFingerprint,
				"requires_approval": true,
				"has_pairing_code":  hasPairingCode,
				"allow_control":     policy.AllowControl,
			})
		}
		m.workers.Go(func() { m.awaitApproval(e) })
	case "answer":
		if e == nil || e.role != ipc.UI || e.state != Connecting {
			m.log.Debug("answer ignored", "session_id", p.SessionID, "peer", from,
				"reason", "no matching connecting ui session")
			return ""
		}
		m.log.Info("answer received", "session_id", e.id, "role", e.role,
			"candidates", len(p.Candidates), "summary", candidateSummary(p.Candidates))
		select {
		case e.answers <- p:
		default:
			m.log.Warn("answer dropped", "session_id", e.id, "reason", "answer channel full")
		}
	case "candidate":
		if e == nil || e.state != Connecting || p.Candidate == nil {
			m.log.Debug("trickle candidate ignored", "session_id", p.SessionID, "peer", from,
				"reason", "no connecting session for candidate")
			return ""
		}
		m.log.Debug("trickle candidate received", "session_id", e.id, "role", e.role,
			"addr", p.Candidate.Addr, "family", p.Candidate.Family, "type", p.Candidate.Type)
		select {
		case e.updates <- *p.Candidate:
		default:
			m.log.Warn("trickle candidate dropped", "session_id", e.id, "addr", p.Candidate.Addr,
				"reason", "candidate queue full")
		}
	case "relay":
		if e == nil || e.state != Connecting {
			m.log.Debug("relay request ignored", "session_id", p.SessionID, "peer", from,
				"reason", "no connecting session")
			return ""
		}
		m.log.Info("relay requested by peer", "session_id", e.id, "role", e.role,
			"relay_url", e.relayURL, "relay_enabled", e.relayEnabled)
		select {
		case e.relayReq <- struct{}{}:
		default:
			m.log.Debug("relay request coalesced", "session_id", e.id)
		}
	case "reject":
		if e != nil && e.state == Connecting {
			m.log.Info("peer rejected session", "session_id", e.id, "role", e.role,
				"reason", p.Reason)
			// The reason is peer-controlled and ends up in a session.state event.
			m.finishLocked(e, fault("SIGNAL_REJECTED", errors.New(eventText(p.Reason, maxEventReason))))
		}
	}
	return ""
}

// Offline can arrive at any time, including after direct QUIC has started.
func (m *Manager) Offline(peer string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, e := range m.sessions {
		if e.peer == peer && e.role == ipc.UI && e.state == Connecting {
			m.finishLocked(e, fault("DEVICE_OFFLINE", errors.New("peer is offline")))
		}
	}
}

func pickPublicIP(candidates []signal.Candidate) string {
	for _, c := range candidates {
		if c.Type == "srflx" {
			if host, _, err := net.SplitHostPort(c.Addr); err == nil && host != "" {
				return host
			}
		}
	}
	for _, c := range candidates {
		host, _, err := net.SplitHostPort(c.Addr)
		if err != nil || host == "" {
			continue
		}
		if addr, err := netip.ParseAddr(host); err == nil && !addr.IsLoopback() {
			return host
		}
	}
	return ""
}
