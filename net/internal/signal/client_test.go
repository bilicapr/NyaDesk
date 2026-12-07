package signal

import (
	"testing"
	"time"
)

func TestReconnectDelaySchedule(t *testing.T) {
	want := []time.Duration{
		300 * time.Millisecond,
		1 * time.Second,
		2 * time.Second,
		5 * time.Second,
		5 * time.Second,
		5 * time.Second,
	}
	for attempt, d := range want {
		if got := reconnectDelay(attempt); got != d {
			t.Fatalf("reconnectDelay(%d) = %v, want %v", attempt, got, d)
		}
	}
}
