package main

import "testing"

func TestResolvePairingCodePrefersTheExplicitField(t *testing.T) {
	if got := resolvePairingCode("hunter2hunter2", "aBc123"); got != "aBc123" {
		t.Fatalf("resolvePairingCode() = %q, want the explicit pairing code", got)
	}
}

func TestResolvePairingCodePromotesASixCharacterPassword(t *testing.T) {
	cases := map[string]string{
		"123456": "123456",
		" aBc123 ": "aBc123",
	}
	for password, want := range cases {
		if got := resolvePairingCode(password, ""); got != want {
			t.Fatalf("resolvePairingCode(%q) = %q, want %q", password, got, want)
		}
	}
}

func TestResolvePairingCodeIgnoresLongerPasswords(t *testing.T) {
	for _, password := range []string{"", "1234567", "hunter2", "abc-12"} {
		if got := resolvePairingCode(password, ""); got != "" {
			t.Fatalf("resolvePairingCode(%q) = %q, want no pairing code", password, got)
		}
	}
}
