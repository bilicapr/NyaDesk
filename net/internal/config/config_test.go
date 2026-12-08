package config

import "testing"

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
