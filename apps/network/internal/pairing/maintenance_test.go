package pairing

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"slices"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/signal"
)

type testPairingClient struct {
	mu           sync.Mutex
	requests     []signal.PairingRequest
	minted       int
	consumedCode string
	mintFailures int
}

func (c *testPairingClient) CreatePairingOpts(_ context.Context, req signal.PairingRequest) (signal.Pairing, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.requests = append(c.requests, req)
	if req.Renew && req.Code == c.consumedCode {
		// The real server answers a renewal of a consumed code with HTTP 410
		// PAIR_CODE_EXPIRED until the consumed row is purged from the grace table.
		return signal.Pairing{}, &signal.Fault{Code: "PAIR_CODE_EXPIRED", Message: "Pairing code is no longer valid"}
	}
	if !req.Renew && req.Code == "" && c.mintFailures > 0 {
		c.mintFailures--
		return signal.Pairing{}, &signal.Fault{Code: "SIGNAL_REJECTED", Message: "temporary failure"}
	}
	code := req.Code
	if code == "" {
		c.minted++
		code = fmt.Sprintf("%06d", c.minted)
	}
	return signal.Pairing{Code: code, ExpiresAt: time.Now().UnixMilli() + req.TTLMs}, nil
}

func (c *testPairingClient) history() []signal.PairingRequest {
	c.mu.Lock()
	defer c.mu.Unlock()
	return slices.Clone(c.requests)
}

func (c *testPairingClient) consume(code string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.consumeLocked(code)
}

func (c *testPairingClient) consumeLocked(code string) {
	c.consumedCode = code
}

type maintenanceHarness struct {
	*Maintenance
	mu     sync.Mutex
	state  Snapshot
	client *testPairingClient
}

func (h *maintenanceHarness) snapshot() Snapshot {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.state
}

func (h *maintenanceHarness) update(change func(*Snapshot)) {
	h.mu.Lock()
	defer h.mu.Unlock()
	change(&h.state)
}

func startMaintenance(t *testing.T, cfg config.Settings) *maintenanceHarness {
	t.Helper()
	client := &testPairingClient{}
	h := &maintenanceHarness{
		Maintenance: NewMaintenance(), client: client,
		state: Snapshot{Client: client, Needed: true, Policy: PolicyFor(cfg)},
	}
	ctx, cancel := context.WithCancel(t.Context())
	t.Cleanup(cancel)
	go h.Run(ctx, slog.New(slog.NewTextHandler(io.Discard, nil)), func() Snapshot {
		s := h.snapshot()
		if s.Client == nil {
			return Snapshot{}
		}
		return s
	},
		func(_ Snapshot, value signal.Pairing, secondary bool) bool {
			h.update(func(s *Snapshot) {
				if secondary {
					s.Custom = value
				} else {
					s.Primary = value
				}
			})
			return true
		})
	h.Notify(Check)
	synctest.Wait()
	return h
}

func TestTimedPairingRotatesAtExpiry(t *testing.T) {
	for _, policy := range []struct {
		name     string
		interval time.Duration
	}{{"5m", 5 * time.Minute}, {"1h", time.Hour}, {"12h", 12 * time.Hour}, {"24h", 24 * time.Hour}} {
		t.Run(policy.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				h := startMaintenance(t, config.Settings{PairingRefresh: policy.name})
				initial := h.snapshot().Primary
				if requests := h.client.history(); len(requests) != 1 || requests[0].TTLMs != policy.interval.Milliseconds() || initial.Code == "" {
					t.Fatalf("initial temporary code has the wrong lease: %+v, %+v", initial, requests)
				}
				time.Sleep(policy.interval - time.Second)
				h.Notify(SessionEnded)
				h.Notify(Check) // reconnect / frontend attach
				synctest.Wait()
				if requests := h.client.history(); len(requests) != 1 || h.snapshot().Primary != initial {
					t.Fatalf("rotated early: %+v", requests)
				}
				time.Sleep(time.Second)
				synctest.Wait()
				if requests := h.client.history(); len(requests) != 2 || h.snapshot().Primary.Code == initial.Code || h.snapshot().Primary.ExpiresAt-initial.ExpiresAt != policy.interval.Milliseconds() {
					t.Fatalf("did not rotate at the selected interval: %+v, %+v", h.snapshot().Primary, requests)
				}
			})
		})
	}
}

func TestAfterSessionKeepsCodeAcrossRenewalAndReconnect(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startMaintenance(t, config.Settings{PairingRefresh: "after_session"})
		initial := h.snapshot().Primary
		time.Sleep(time.Minute)
		h.update(func(s *Snapshot) { s.Client = nil })
		h.Notify(Check)
		synctest.Wait()
		h.update(func(s *Snapshot) { s.Client = h.client })
		h.Notify(Check)
		synctest.Wait()
		if requests := h.client.history(); h.snapshot().Primary != initial || len(requests) != 1 {
			t.Fatal("reconnect replaced a still-valid code")
		}
		time.Sleep(4 * time.Minute) // past the original expiry
		synctest.Wait()
		if requests := h.client.history(); len(requests) != 2 || !requests[1].Renew || requests[1].Code != initial.Code ||
			h.snapshot().Primary.Code != initial.Code || h.snapshot().Primary.ExpiresAt <= initial.ExpiresAt {
			t.Fatalf("lease was not renewed in place: %+v", requests)
		}

		// Even an actual session end while disconnected must not be lost.
		h.update(func(s *Snapshot) { s.Client = nil })
		h.Notify(SessionEnded)
		synctest.Wait()
		if requests := h.client.history(); len(requests) != 2 {
			t.Fatal("attempted rotation while offline")
		}
		h.update(func(s *Snapshot) { s.Client = h.client })
		h.Notify(Check)
		synctest.Wait()
		if requests := h.client.history(); len(requests) != 3 || requests[2].Renew || h.snapshot().Primary.Code == initial.Code {
			t.Fatalf("didn't rotate after session end: %+v", requests)
		}
	})
}

func TestPairingOffAndCustomDoNotRotateOnSessionEnd(t *testing.T) {
	for _, cfg := range []config.Settings{
		{PairingRefresh: "off"},
		{PairingRefresh: "after_session", PairingMode: "custom", PairingCustomCode: "Aa1234"},
		{PairingRefresh: "5m", PairingMode: "custom", PairingCustomCode: "Aa1234"},
	} {
		t.Run(cfg.PairingRefresh+"/"+cfg.PairingMode, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				h := startMaintenance(t, cfg)
				initial := h.snapshot().Primary
				h.Notify(SessionEnded)
				synctest.Wait()
				if requests := h.client.history(); h.snapshot().Primary != initial || len(requests) != 1 {
					t.Fatalf("unexpected rotation after the session: %+v", requests)
				}
				time.Sleep(time.Until(time.UnixMilli(initial.ExpiresAt)))
				synctest.Wait()
				if requests := h.client.history(); h.snapshot().Primary.Code != initial.Code || h.snapshot().Primary.ExpiresAt <= initial.ExpiresAt {
					t.Fatalf("code was not preserved on renewal: %+v", requests)
				}
			})
		})
	}
}

func TestPairingSwitchesCadenceAndManualRefreshResetsTimer(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startMaintenance(t, config.Settings{PairingRefresh: "after_session", PairingMode: "both", PairingCustomCode: "Aa1234"})
		custom, initial := h.snapshot().Custom, h.snapshot().Primary
		h.update(func(s *Snapshot) {
			s.Policy = PolicyFor(config.Settings{PairingRefresh: "5m", PairingMode: "both", PairingCustomCode: "Aa1234"})
		})
		h.Notify(PolicyChanged)
		synctest.Wait()
		timed := h.snapshot().Primary
		if requests := h.client.history(); timed.Code == initial.Code || h.snapshot().Custom != custom || len(requests) != 3 {
			t.Fatalf("changing cadence did not only replace the temporary code: %+v", requests)
		}
		time.Sleep(time.Minute)
		manual, err := h.client.CreatePairingOpts(t.Context(), h.snapshot().Policy.NewRequest())
		if err != nil {
			t.Fatal(err)
		}
		h.update(func(s *Snapshot) { s.Primary = manual })
		h.Notify(Check)
		synctest.Wait()
		time.Sleep(time.Until(time.UnixMilli(timed.ExpiresAt)))
		synctest.Wait()
		if requests := h.client.history(); h.snapshot().Primary != manual || len(requests) != 4 {
			t.Fatal("old automatic deadline overwrote the manually refreshed code")
		}
		time.Sleep(time.Minute)
		synctest.Wait()
		if requests := h.client.history(); h.snapshot().Primary.Code == manual.Code || h.snapshot().Custom != custom || len(requests) != 5 {
			t.Fatal("automatic timer did not restart from the manual refresh")
		}
	})
}

func TestPairingReplacesConsumedTemporaryCode(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startMaintenance(t, config.Settings{})
		consumed := h.snapshot().Primary.Code
		h.client.consume(consumed)
		time.Sleep(shortLease - renewLead)
		synctest.Wait()
		if requests := h.client.history(); len(requests) != 3 || !requests[1].Renew || requests[2].Renew || h.snapshot().Primary.Code == consumed {
			t.Fatalf("consumed code was not replaced: %+v", requests)
		}
	})
}

// A renewal rejected with 410 PAIR_CODE_EXPIRED must mint a replacement on the
// same pass (not wait for the server to purge the consumed row), and the stale
// code must be cleared from the display if the replacement mint also fails.
func TestPairingExpiredRenewalRollsBackDisplayAndMintsFresh(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startMaintenance(t, config.Settings{})
		consumed := h.snapshot().Primary.Code
		h.client.mu.Lock()
		h.client.consumeLocked(consumed)
		h.client.mintFailures = 1
		h.client.mu.Unlock()
		time.Sleep(shortLease - renewLead)
		synctest.Wait()
		requests := h.client.history()
		if len(requests) != 3 || !requests[1].Renew || requests[2].Renew || requests[2].Code != "" {
			t.Fatalf("expired renewal did not immediately attempt a fresh mint: %+v", requests)
		}
		// The fresh mint failed: the consumed code must no longer be displayed.
		if got := h.snapshot().Primary; got.Code != "" {
			t.Fatalf("stale code %q is still displayed after its renewal was refused", got.Code)
		}
		// The retry must mint fresh (not renew the dead code) and restore display.
		time.Sleep(10 * time.Second)
		synctest.Wait()
		requests = h.client.history()
		if len(requests) != 4 || requests[3].Renew || requests[3].Code != "" {
			t.Fatalf("retry did not mint a fresh code: %+v", requests)
		}
		if got := h.snapshot().Primary.Code; got == "" || got == consumed {
			t.Fatalf("replacement code was not displayed: %q", got)
		}
	})
}
