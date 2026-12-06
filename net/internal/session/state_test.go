package session

import (
	"testing"

	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
)

func TestTransitions(t *testing.T) {
	allowed := map[State]map[State]bool{
		"":          {Connecting: true},
		Connecting:  {Authorizing: true, Closed: true, Failed: true},
		Authorizing: {Connected: true, Closed: true, Failed: true},
		Connected:   {Closed: true, Failed: true},
	}
	states := []State{"", Connecting, Authorizing, Connected, Closed, Failed}
	for _, from := range states {
		for _, to := range states {
			if got := transition(from, to); got != allowed[from][to] {
				t.Errorf("transition %q -> %q = %v", from, to, got)
			}
		}
	}
}

func TestSessionID(t *testing.T) {
	if id, ok := parseID("18446744073709551615"); !ok || id != ^uint64(0) {
		t.Fatalf("maximum ID: %d, %v", id, ok)
	}
	for _, invalid := range []string{"", "0", "042", "+42", "-1", "18446744073709551616"} {
		if _, ok := parseID(invalid); ok {
			t.Errorf("accepted %q", invalid)
		}
	}
}

func TestNetworkErrors(t *testing.T) {
	if got := networkFault(punch.ErrEmpty).Code; got != CandidatesEmpty {
		t.Errorf("empty candidates: %s", got)
	}
	if got := networkFault(punch.ErrTimeout).Code; got != ProbeTimeout {
		t.Errorf("probe timeout: %s", got)
	}
	if got := networkFault(quicx.ErrPeerIdentity).Code; got != IdentityMismatch {
		t.Errorf("fingerprint mismatch: %s", got)
	}
}
