package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
)

const DefaultServer = "http://127.0.0.1:8787"

var profilePattern = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,31}$`)
var pairingCodePattern = regexp.MustCompile(`^[A-Za-z0-9]{6}$`)

// ValidPairingCode accepts temporary numeric codes and case-sensitive custom codes.
func ValidPairingCode(code string) bool {
	return pairingCodePattern.MatchString(code)
}

// Profiles are lowercase on all platforms because Windows pipe names are case insensitive.
func ValidProfile(profile string) bool {
	return profilePattern.MatchString(profile) && !strings.HasSuffix(profile, "-media")
}

type Settings struct {
	ServerURL string   `json:"server_url"`
	STUN      []string `json:"stun"`
	// AutoAccept lets incoming sessions proceed without the local host app
	// approving each one (the host still honors its own CLI flags).
	AutoAccept bool `json:"auto_accept"`
	// AllowControl is the default keyboard/mouse grant for accepted sessions.
	AllowControl bool `json:"allow_control"`
	// AllowConnections lets other devices start incoming sessions on this one.
	// Nil defaults to true; an explicit false is persisted and blocks new offers.
	AllowConnections *bool `json:"allow_connections,omitempty"`
	// FPS and BitrateKbps are the capture quality offered to the local host
	// daemon for incoming sessions (the host's CLI flags still win).
	FPS         int `json:"fps"`
	BitrateKbps int `json:"bitrate_kbps"`
	// Resolution caps the encoded frame: auto, native, 2160p, 1440p, 1080p,
	// 720p or 540p.
	Resolution string `json:"resolution"`
	// Codec is h264 or hevc for the capture stream.
	Codec string `json:"codec"`
	// AllowInsecureHTTP permits plain http to non-loopback signaling servers.
	// Testing only: device tokens would travel unencrypted.
	AllowInsecureHTTP bool `json:"allow_insecure_http"`
	// PreferPhysicalUDP opts in to binding P2P/STUN sockets to hardware on Windows.
	// Read at daemon startup; signaling and relay do not use these sockets.
	PreferPhysicalUDP bool `json:"prefer_physical_udp,omitempty"`
	// PairingRefresh decides when the temporary pairing code rotates:
	// after_session (default), 5m, 1h, 12h, 24h or off.
	PairingRefresh string `json:"pairing_refresh"`
	// PairingMode picks which codes verify this device: temporary (default),
	// custom or both.
	PairingMode string `json:"pairing_mode"`
	// PairingCustomCode is the case-sensitive, six-character code used by custom and both modes.
	PairingCustomCode string `json:"pairing_custom_code"`
	// EnableRelay allows falling back to end-to-end encrypted QUIC over WebSocket relay
	// when direct UDP hole punching fails (e.g. symmetric NAT). Nil defaults to true.
	EnableRelay *bool `json:"enable_relay,omitempty"`
	// RelayURL optionally overrides the base URL used for /v1/relay (defaults to ServerURL).
	RelayURL string `json:"relay_url,omitempty"`
	// RelayToken is the explicit credential presented to a relay whose origin
	// differs from ServerURL (scheme+host+port). The signaling device token is
	// only valid on the signaling origin, so it is never sent to a cross-origin
	// relay: such a relay needs this value, and is refused without it.
	// Relays that share the signaling origin keep using the device token and
	// ignore this field.
	RelayToken string `json:"relay_token,omitempty"`
}

// RelayEnabled reports whether relay fallback is enabled (defaults to true).
func (s Settings) RelayEnabled() bool {
	return s.EnableRelay == nil || *s.EnableRelay
}

// ConnectionsAllowed reports whether incoming sessions are accepted (default true).
func (s Settings) ConnectionsAllowed() bool {
	return s.AllowConnections == nil || *s.AllowConnections
}

// EffectiveRelayURL returns the base URL for relay fallback.
func (s Settings) EffectiveRelayURL() string {
	if s.RelayURL != "" {
		return strings.TrimRight(s.RelayURL, "/")
	}
	return strings.TrimRight(s.ServerURL, "/")
}

// RelayCrossOrigin reports whether relay fallback talks to a different origin
// than the signaling server, i.e. whether the signaling device token is out of
// scope for the relay. Empty or unusable URLs count as cross-origin so callers
// fail closed instead of assuming a shared trust domain.
func (s Settings) RelayCrossOrigin() bool {
	return !SameOrigin(s.ServerURL, s.EffectiveRelayURL())
}

// Origin normalizes an HTTP(S) base URL to scheme://host:port. It reports false
// for empty input, non-HTTP(S) schemes, unparseable URLs and missing hosts, so
// callers can fail closed rather than treat two unusable values as equal.
func Origin(raw string) (string, bool) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Hostname() == "" {
		return "", false
	}
	scheme := strings.ToLower(u.Scheme)
	port := u.Port()
	if port == "" {
		switch scheme {
		case "https":
			port = "443"
		case "http":
			port = "80"
		default:
			return "", false
		}
	}
	n, err := strconv.Atoi(port)
	if err != nil || n <= 0 || n > 65535 {
		return "", false
	}
	host := strings.ToLower(u.Hostname())
	// Collapse equivalent IPv6 spellings (e.g. ::1 and 0:0::1).
	if ip := net.ParseIP(host); ip != nil {
		host = ip.String()
	}
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	return scheme + "://" + host + ":" + strconv.Itoa(n), true
}

// SameOrigin reports whether two HTTP(S) base URLs share an origin, i.e. the
// same scheme, host and effective port. Comparison ignores letter case, default
// ports (443/80), trailing slashes, paths and queries. Empty, unparseable or
// non-HTTP(S) input never matches, so a credential scope is never widened by a
// blank value.
func SameOrigin(a, b string) bool {
	oa, okA := Origin(a)
	ob, okB := Origin(b)
	return okA && okB && oa == ob
}

func DefaultDataDir(profile string) (string, error) {
	base, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	name := "nyadesk"
	if runtime.GOOS == "windows" {
		name = "NyaDesk"
	}
	base = filepath.Join(base, name)
	if profile != "default" {
		base = filepath.Join(base, "profiles", profile)
	}
	return base, nil
}

var DefaultSTUN = []string{
	"stun.cloudflare.com:3478",
	"stun.miwifi.com:3478",
	"stun.l.google.com:19302",
}

func Load(dir string) (Settings, error) {
	cfg := Settings{ServerURL: DefaultServer, STUN: append([]string(nil), DefaultSTUN...), AllowControl: true, FPS: 60, BitrateKbps: 8000, Resolution: "auto", Codec: "h264", PairingRefresh: "after_session", PairingMode: "temporary"}
	b, err := os.ReadFile(filepath.Join(dir, "settings.json"))
	if err == nil {
		// Unmarshal keeps defaults (AllowControl, FPS, BitrateKbps) for fields
		// that older settings files do not contain.
		err = json.Unmarshal(b, &cfg)
	} else if errors.Is(err, os.ErrNotExist) {
		err = nil
	}
	if err == nil {
		err = cfg.Validate()
	}
	return cfg, err
}

func (s Settings) Validate() error {
	u, err := url.Parse(s.ServerURL)
	if err != nil || u.Hostname() == "" || (u.Scheme != "https" && u.Scheme != "http") || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return errors.New("server_url must be an HTTP(S) URL without credentials, query or fragment")
	}
	if u.Scheme == "http" {
		host := u.Hostname()
		if ip := net.ParseIP(host); !strings.EqualFold(host, "localhost") && (ip == nil || !ip.IsLoopback()) {
			if !s.AllowInsecureHTTP {
				return errors.New("server_url requires HTTPS outside loopback (or enable allow_insecure_http for testing)")
			}
		}
	}
	if s.RelayURL != "" {
		ru, err := url.Parse(s.RelayURL)
		if err != nil || ru.Hostname() == "" || (ru.Scheme != "https" && ru.Scheme != "http") || ru.User != nil || ru.RawQuery != "" || ru.Fragment != "" {
			return errors.New("relay_url must be an HTTP(S) URL without credentials, query or fragment")
		}
		if ru.Scheme == "http" {
			host := ru.Hostname()
			if ip := net.ParseIP(host); !strings.EqualFold(host, "localhost") && (ip == nil || !ip.IsLoopback()) {
				if !s.AllowInsecureHTTP {
					return errors.New("relay_url requires HTTPS outside loopback (or enable allow_insecure_http for testing)")
				}
			}
		}
	}
	if len(s.RelayToken) > 4096 {
		return errors.New("relay_token must be at most 4096 characters")
	}
	if strings.IndexFunc(s.RelayToken, func(r rune) bool { return r <= ' ' || r == 0x7f }) >= 0 {
		return errors.New("relay_token must not contain whitespace or control characters")
	}
	if len(s.STUN) > 16 {
		return errors.New("at most 16 STUN servers are supported")
	}
	if s.FPS < 1 || s.FPS > 240 {
		return errors.New("fps must be between 1 and 240")
	}
	if s.BitrateKbps < 1 || s.BitrateKbps > 500_000 {
		return errors.New("bitrate_kbps must be between 1 and 500000 (500 Mbps)")
	}
	switch s.Resolution {
	case "auto", "native", "2160p", "1440p", "1080p", "720p", "540p":
	default:
		return errors.New("resolution must be auto, native, 2160p, 1440p, 1080p, 720p or 540p")
	}
	switch s.Codec {
	case "h264", "hevc":
	default:
		return errors.New("codec must be h264 or hevc")
	}
	switch s.PairingRefresh {
	case "", "after_session", "off":
	default:
		if PairingInterval(s.PairingRefresh) == 0 {
			return errors.New("pairing_refresh must be after_session, 5m, 1h, 12h, 24h or off")
		}
	}
	switch s.PairingMode {
	case "", "temporary", "custom", "both":
	default:
		return errors.New("pairing_mode must be temporary, custom or both")
	}
	if s.PairingCustomCode != "" && !ValidPairingCode(s.PairingCustomCode) {
		return errors.New("pairing_custom_code must contain six ASCII letters or digits")
	}
	for _, addr := range s.STUN {
		host, port, err := net.SplitHostPort(addr)
		p, portErr := strconv.ParseUint(port, 10, 16)
		if err != nil || host == "" || portErr != nil || p == 0 {
			return fmt.Errorf("invalid STUN address %q (expected host:port)", addr)
		}
	}
	return nil
}

func (s Settings) Save(dir string) error {
	if err := s.Validate(); err != nil {
		return err
	}
	return WriteJSON(filepath.Join(dir, "settings.json"), s)
}

// WriteJSON replaces a state file only after the complete replacement has been written.
func WriteJSON(path string, value any) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".nyadesk-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	enc := json.NewEncoder(f)
	enc.SetIndent("", "  ")
	err = enc.Encode(value)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}
