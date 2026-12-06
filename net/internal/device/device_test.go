package device

import (
	"encoding/hex"
	"testing"
)

func TestDeviceIdentityVector(t *testing.T) {
	// RFC 8032 test vector public key.
	pub, err := hex.DecodeString("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
	if err != nil {
		t.Fatal(err)
	}
	if got := ID(pub); got != "69Z55RX3C" || !ValidID(got) {
		t.Fatalf("device ID = %q", got)
	}
	if got := Fingerprint(pub); got != "21fe31dfa154a261626bf854046fd2271b7bed4b6abe45aa58877ef47f9721b9" {
		t.Fatalf("public key fingerprint = %q", got)
	}
	if got := CertFingerprint(pub); got != "06e3fd8fda29bb60ab59557de61edb0aecdb231134be30e75b455f8e1b792fa9" {
		t.Fatalf("SPKI fingerprint = %q", got)
	}
	for _, bad := range []string{"69Z55RX30", "69Z55RX31", "69Z55RX3I", "69Z55RX3O", "69z55rx3c", "69Z55RX3CL"} {
		if ValidID(bad) {
			t.Errorf("accepted invalid ID %q", bad)
		}
	}
}

func TestIdentityPersistsAndScopesToken(t *testing.T) {
	dir := t.TempDir()
	first, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := first.SaveToken("https://worker.invalid", "mock-token"); err != nil {
		t.Fatal(err)
	}
	next, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if first.ID != next.ID || first.Fingerprint != next.Fingerprint {
		t.Fatal("identity changed after reloading")
	}
	if next.Token("https://worker.invalid") != "mock-token" || next.Token("https://another.invalid") != "" {
		t.Fatal("token not restored or scoped incorrectly")
	}
}
