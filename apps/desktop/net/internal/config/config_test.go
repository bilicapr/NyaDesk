package config

import (
	"strings"
	"testing"
)

func baseSettings() Settings {
	return Settings{
		ServerURL:    "http://192.168.1.20:8787",
		STUN:         []string{"stun.cloudflare.com:3478"},
		AllowControl: true,
		FPS:          30,
		BitrateKbps:  4000,
		Resolution:   "auto",
		Codec:        "h264",
	}
}

func TestInsecureHTTPPolicy(t *testing.T) {
	settings := baseSettings()
	if err := settings.Validate(); err == nil {
		t.Fatal("plain http to a LAN address must be rejected by default")
	}
	settings.AllowInsecureHTTP = true
	if err := settings.Validate(); err != nil {
		t.Fatalf("allow_insecure_http must permit LAN http: %v", err)
	}
}

func TestLoopbackHTTPAlwaysAllowed(t *testing.T) {
	for _, url := range []string{"http://127.0.0.1:8787", "http://localhost:8787", "https://example.com"} {
		settings := baseSettings()
		settings.ServerURL = url
		if err := settings.Validate(); err != nil {
			t.Fatalf("%s should be accepted: %v", url, err)
		}
	}
}

func TestPairingCustomCode(t *testing.T) {
	settings := baseSettings()
	settings.ServerURL = DefaultServer
	for _, test := range []struct {
		code  string
		valid bool
	}{
		{"", true}, {"123456", true}, {"aBc123", true}, {"ABCDEF", true}, {"abcdef", true},
		{"aBc12", false}, {"aBc1234", false}, {"aB-123", false}, {"Ａb1234", false}, {"aBc123\n", false},
	} {
		settings.PairingCustomCode = test.code
		if err := settings.Validate(); (err == nil) != test.valid {
			t.Errorf("Validate(custom code %q) = %v; want accepted=%v", test.code, err, test.valid)
		}
	}
}

func TestFiveMinutePairingRefreshPersists(t *testing.T) {
	dir := t.TempDir()
	settings, err := Load(dir)
	if err != nil || settings.PairingRefresh != "after_session" {
		t.Fatalf("default refresh = %q, %v; want after_session", settings.PairingRefresh, err)
	}
	settings.PairingRefresh = "5m"
	if err := settings.Validate(); err != nil {
		t.Fatal(err)
	}
	if err := settings.Save(dir); err != nil {
		t.Fatal(err)
	}
	saved, err := Load(dir)
	if err != nil || saved.PairingRefresh != "5m" {
		t.Fatalf("saved refresh = %q, %v; want 5m", saved.PairingRefresh, err)
	}
	settings.PairingRefresh = "6m"
	if err := settings.Validate(); err == nil {
		t.Fatal("unsupported refresh interval accepted")
	}
}

func TestSameOriginNormalization(t *testing.T) {
	same := [][2]string{
		{"https://signal.example", "https://signal.example/"},
		{"https://Signal.Example:443", "https://signal.example"},
		{"https://signal.example:0443", "https://signal.example//"},
		{"http://127.0.0.1:8787", "http://127.0.0.1:8787/v1/relay?session_id=1"},
		{"http://localhost", "http://LOCALHOST:80"},
		{"https://[0:0:0:0:0:0:0:1]:9000", "https://[::1]:9000"},
		{"  https://signal.example  ", "https://signal.example"},
	}
	for _, pair := range same {
		if !SameOrigin(pair[0], pair[1]) {
			t.Errorf("SameOrigin(%q, %q) = false; want true", pair[0], pair[1])
		}
	}
	different := [][2]string{
		{"https://signal.example", "https://relay.example"},
		{"https://signal.example", "https://signal.example:8443"},
		{"https://signal.example", "http://signal.example"}, // scheme differs
		{"https://signal.example", "https://relay.signal.example"},
		{"", ""}, {"https://signal.example", ""}, {"", "https://signal.example"},
		{"ws://signal.example", "ws://signal.example"},         // not HTTP(S)
		{"https://signal.example", "https://signal.example:x"}, // unparseable port
		{"not a url", "not a url"},
		{"", DefaultServer},
	}
	for _, pair := range different {
		if SameOrigin(pair[0], pair[1]) {
			t.Errorf("SameOrigin(%q, %q) = true; want false", pair[0], pair[1])
		}
	}
	if origin, ok := Origin("HTTPS://Signal.Example:443/a/b"); !ok || origin != "https://signal.example:443" {
		t.Errorf("Origin = %q, %v; want https://signal.example:443", origin, ok)
	}
	if _, ok := Origin(""); ok {
		t.Error("empty URL reported an origin")
	}
}

func TestRelayCrossOriginDetection(t *testing.T) {
	settings := baseSettings()
	settings.ServerURL = "https://signal.example"
	// No relay override: relay falls back to the signaling origin (unchanged behavior).
	if settings.RelayCrossOrigin() {
		t.Fatal("default relay is on the signaling origin")
	}
	if settings.EffectiveRelayURL() != "https://signal.example" {
		t.Fatalf("effective relay URL = %q", settings.EffectiveRelayURL())
	}
	settings.RelayURL = "https://SIGNAL.example/"
	if settings.RelayCrossOrigin() {
		t.Fatal("case and trailing slash differences are the same origin")
	}
	settings.RelayURL = "https://relay.example"
	if !settings.RelayCrossOrigin() {
		t.Fatal("a relay on another origin must be reported as cross-origin")
	}
	settings.RelayURL = "http://signal.example:443"
	if !settings.RelayCrossOrigin() {
		t.Fatal("a scheme change must be cross-origin")
	}
}

func TestRelayTokenValidationAndPersistence(t *testing.T) {
	settings := baseSettings()
	settings.ServerURL = "https://signal.example"
	settings.RelayURL = "https://relay.example"
	for _, tc := range []struct {
		token string
		valid bool
	}{
		{"", true},
		{"relay-secret", true},
		{"a-b_c.d~e", true},
		{strings.Repeat("a", 4096), true},
		{strings.Repeat("a", 4097), false},
		{"relay secret", false},
		{"relay\nsecret", false},
		{"relay\x7fsecret", false},
	} {
		settings.RelayToken = tc.token
		if err := settings.Validate(); (err == nil) != tc.valid {
			t.Errorf("Validate(relay_token %q) = %v; want accepted=%v", tc.token, err, tc.valid)
		}
	}

	settings.RelayToken = "relay-secret"
	dir := t.TempDir()
	if err := settings.Save(dir); err != nil {
		t.Fatal(err)
	}
	saved, err := Load(dir)
	if err != nil || saved.RelayToken != "relay-secret" {
		t.Fatalf("saved relay_token = %q, %v; want relay-secret", saved.RelayToken, err)
	}
	if !saved.RelayCrossOrigin() {
		t.Fatal("saved settings lost the cross-origin relay")
	}
}
