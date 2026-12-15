// Package pairing keeps the desktop and mobile pairing policies in sync.
package pairing

import (
	"context"
	"log/slog"
	"math/rand/v2"
	"strings"
	"sync/atomic"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/signal"
)

const (
	shortLease  = 5 * time.Minute
	longLease   = 24*time.Hour + 5*time.Minute
	renewLead   = 30 * time.Second
	idleRecheck = time.Minute
)

type Policy struct {
	refresh, mode, custom string
}

func PolicyFor(cfg config.Settings) Policy {
	p := Policy{refresh: cfg.PairingRefresh, mode: cfg.PairingMode, custom: strings.TrimSpace(cfg.PairingCustomCode)}
	if p.refresh == "" {
		p.refresh = "after_session"
	}
	if p.mode == "" || p.custom == "" {
		p.mode = "temporary"
	}
	return p
}

// NewRequest replaces a temporary code or registers the exact custom code.
// Timed temporary codes expire at the next rotation, not at the renewal margin.
func (p Policy) NewRequest() signal.PairingRequest {
	ttl := shortLease
	if interval := config.PairingInterval(p.refresh); interval > 0 {
		ttl = interval
	} else if p.refresh == "off" {
		ttl = longLease
	}
	req := signal.PairingRequest{TTLMs: ttl.Milliseconds()}
	if p.mode == "custom" {
		req.Code = p.custom
	}
	return req
}

func (p Policy) rotateOnSessionEnd() bool {
	return p.mode != "custom" && p.refresh == "after_session"
}

func (p Policy) timed() bool {
	return p.mode != "custom" && config.PairingInterval(p.refresh) > 0
}

func (p Policy) primaryDue(code signal.Pairing) time.Time {
	if code.Code == "" || code.ExpiresAt <= 0 {
		return time.Time{}
	}
	if p.timed() {
		return time.UnixMilli(code.ExpiresAt)
	}
	return renewAt(code)
}

func renewAt(code signal.Pairing) time.Time {
	if code.Code == "" || code.ExpiresAt <= 0 {
		return time.Time{}
	}
	return time.UnixMilli(code.ExpiresAt).Add(-renewLead)
}

type Client interface {
	CreatePairingOpts(context.Context, signal.PairingRequest) (signal.Pairing, error)
}

// Snapshot binds one pass of maintenance to a connected client and its settings.
// The owner validates Client and Revision again before publishing a result.
type Snapshot struct {
	Client          Client
	Revision        uint64
	Policy          Policy
	Primary, Custom signal.Pairing
	Needed          bool
}

type Trigger uint32

const (
	Check Trigger = 1 << iota // startup, reconnect, frontend attach, or manual refresh published
	PolicyChanged
	SessionEnded
)

// Maintenance coalesces wakes without losing the reason for each wake. A plain
// reconnect must not be mistaken for a request to replace a still-valid code.
type Maintenance struct {
	wake    chan struct{}
	pending atomic.Uint32
}

func NewMaintenance() *Maintenance {
	return &Maintenance{wake: make(chan struct{}, 1)}
}

func (m *Maintenance) Notify(reason Trigger) {
	m.pending.Or(uint32(reason))
	select {
	case m.wake <- struct{}{}:
	default:
	}
}

// Run renews stable codes in place, replaces timed codes at expiry, and honors
// session-end rotation only when selected. It does not change the signaling API.
func (m *Maintenance) Run(ctx context.Context, log *slog.Logger, snapshot func() Snapshot,
	store func(s Snapshot, value signal.Pairing, secondary bool) bool,
) {
	var timer *time.Timer
	var timerC <-chan time.Time
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	reset := func(delay time.Duration) {
		if timer == nil {
			timer = time.NewTimer(delay)
		} else {
			timer.Reset(delay)
		}
		timerC = timer.C
	}
	var rotation Trigger
	var failures int
	for {
		select {
		case <-ctx.Done():
			return
		case <-m.wake:
		case <-timerC:
			timerC = nil
		}
		reason := Trigger(m.pending.Swap(0))
		s := snapshot()
		rotation |= reason & (PolicyChanged | SessionEnded)
		if s.Client == nil {
			// Reconnect triggers a new check; don't discard an end of session
			// or a policy change just because signaling is down at the moment.
			continue
		}
		if !s.Policy.rotateOnSessionEnd() {
			rotation &^= SessionEnded
		}
		if !s.Needed && reason&Check == 0 && rotation == 0 {
			reset(idleRecheck)
			continue
		}

		var secondaryDue time.Time
		if s.Policy.mode == "both" {
			secondaryDue = renewAt(s.Custom)
			if s.Custom.Code != s.Policy.custom || !time.Now().Before(secondaryDue) {
				res, err := create(ctx, s.Client, signal.PairingRequest{Code: s.Policy.custom, TTLMs: longLease.Milliseconds()})
				if err != nil {
					log.Warn("custom pairing code registration failed", "error", err)
					secondaryDue = time.Now().Add(time.Minute)
				} else if !store(s, res, true) {
					continue
				} else {
					secondaryDue = renewAt(res)
				}
			}
		}

		primaryDue := s.Policy.primaryDue(s.Primary)
		if rotation != 0 || !time.Now().Before(primaryDue) {
			req := s.Policy.NewRequest()
			if req.Code == "" && !s.Policy.timed() && rotation == 0 && s.Primary.Code != "" {
				req.Code, req.Renew = s.Primary.Code, true
			}
			res, err := create(ctx, s.Client, req)
			if err != nil && req.Renew && pairingCodeGone(err) {
				// The old code was consumed, purged or expired (a consumed code
				// answers a renewal with 410 PAIR_CODE_EXPIRED until its grace row
				// is cleaned up). It can never be renewed again: roll back the
				// stale display first so a failed re-mint never leaves a dead code
				// shown, then mint a replacement immediately.
				if !store(s, signal.Pairing{}, false) {
					continue
				}
				s.Primary = signal.Pairing{}
				log.Info("pairing code is no longer renewable; minting a replacement",
					"code", signal.ErrorCode(err))
				res, err = create(ctx, s.Client, s.Policy.NewRequest())
			}
			if err != nil {
				failures++
				wait := retryDelay(failures, err)
				log.Warn("auto pairing refresh failed", "error", err, "retry_in", wait.Round(time.Millisecond))
				reset(wait)
				continue
			}
			if !store(s, res, false) {
				continue
			}
			rotation, failures = 0, 0
			primaryDue = s.Policy.primaryDue(res)
		}
		if !secondaryDue.IsZero() && secondaryDue.Before(primaryDue) {
			primaryDue = secondaryDue
		}
		if wait := time.Until(primaryDue); wait > 0 {
			reset(wait)
		} else {
			// Stale server timestamps must not lead to a tight retry loop.
			reset(renewLead)
		}
	}
}

// pairingCodeGone reports whether a renewal was refused because the old code
// can no longer be renewed. The server answers a consumed/expired code with
// 410 PAIR_CODE_EXPIRED; a purged row answers 404 PAIR_CODE_INVALID.
func pairingCodeGone(err error) bool {
	switch signal.ErrorCode(err) {
	case "PAIR_CODE_INVALID", "PAIR_CODE_EXPIRED":
		return true
	default:
		return false
	}
}

func create(ctx context.Context, client Client, req signal.PairingRequest) (signal.Pairing, error) {
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	return client.CreatePairingOpts(ctx, req)
}

func retryDelay(failures int, err error) time.Duration {
	base := 5 * time.Second
	if code := signal.ErrorCode(err); code == "RATE_LIMITED" || code == "PAIR_CODE_TAKEN" {
		base = 30 * time.Second
	}
	wait := min(base<<min(failures-1, 4), 120*time.Second)
	// Jitter keeps devices behind a common NAT from retrying in lockstep.
	return wait + time.Duration(rand.Int64N(int64(wait/4)+1))
}
