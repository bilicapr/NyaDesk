package punch

import (
	"net/netip"
	"testing"
)

func TestSTUNCacheTracksSettingsAndInvalidation(t *testing.T) {
	s := &Socket{}
	addr := netip.MustParseAddrPort("192.0.2.10:9000")
	old := []string{"one.example:3478"}
	next := []string{"two.example:3478"}
	_, _, epoch := s.stunSnapshot(old)
	s.setCachedSTUN(addr, old, epoch)
	if got, _, _ := s.stunSnapshot(old); got != addr {
		t.Fatalf("matching STUN settings did not share cached address: %v", got)
	}
	for _, servers := range [][]string{next, nil} {
		if got, _, _ := s.stunSnapshot(servers); got.IsValid() {
			t.Fatalf("cached mapping survived a change of servers: %v", got)
		}
	}
	s.invalidateSTUN()
	s.setCachedSTUN(addr, old, epoch) // old asynchronous query completed late
	if got, _, freshEpoch := s.stunSnapshot(old); got.IsValid() || epoch == freshEpoch {
		t.Fatal("stale query repopulated the invalidated cache")
	}
}
