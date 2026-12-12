package session

import (
	"context"
	"fmt"
	"net/netip"
	"os"
	"strings"
	"time"

	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/signal"
)

// stunWaitForCandidates bounds how long the first offer/answer waits for a
// srflx mapping before it goes out with host candidates only.
const stunWaitForCandidates = 1200 * time.Millisecond

func hasSrflx(candidates []signal.Candidate) bool {
	for _, c := range candidates {
		if c.Type == "srflx" {
			return true
		}
	}
	return false
}

func (m *Manager) gatherImmediateAndTrickle(e *entry) []signal.Candidate {
	start := time.Now()
	trickle := func(c signal.Candidate) {
		cand := c
		m.log.Debug("trickling local candidate", "session_id", e.id, "role", e.role,
			"addr", c.Addr, "family", c.Family, "type", c.Type)
		_ = e.signaler.Send(e.ctx, e.peer, signal.Payload{
			Kind:      "candidate",
			SessionID: e.id,
			Candidate: &cand,
		})
	}
	local := e.network.sockets.GatherStream(e.ctx, e.stun, trickle)
	m.log.Info("gather stream returned", "session_id", e.id, "role", e.role,
		"count", len(local), "has_srflx", hasSrflx(local), "summary", candidateSummary(local),
		"elapsed_ms", time.Since(start).Milliseconds())
	if len(local) == 0 {
		m.log.Warn("immediate gather empty; retrying blocking gather", "session_id", e.id, "role", e.role,
			"timeout_ms", gatherTimeout.Milliseconds())
		ctx, cancel := context.WithTimeout(e.ctx, gatherTimeout)
		defer cancel()
		local = e.network.sockets.Gather(ctx, e.stun)
		m.log.Info("blocking gather returned", "session_id", e.id, "role", e.role,
			"count", len(local), "summary", candidateSummary(local),
			"elapsed_ms", time.Since(start).Milliseconds())
	} else if len(e.stun) > 0 && !hasSrflx(local) {
		// GatherStream returns host candidates immediately and refreshes STUN in
		// the background. The first session after start-up has no cached mapping
		// yet, so its offer/answer would carry only private addresses the peer
		// can never reach, and it falls back to relay. Wait briefly for srflx.
		m.log.Info("waiting for srflx mapping before signaling", "session_id", e.id, "role", e.role,
			"wait_ms", stunWaitForCandidates.Milliseconds())
		ctx, cancel := context.WithTimeout(e.ctx, stunWaitForCandidates)
		defer cancel()
		if refreshed := e.network.sockets.Gather(ctx, e.stun); len(refreshed) > 0 {
			local = refreshed
			m.log.Info("srflx wait returned candidates", "session_id", e.id, "role", e.role,
				"count", len(local), "has_srflx", hasSrflx(local), "summary", candidateSummary(local),
				"elapsed_ms", time.Since(start).Milliseconds())
		} else {
			m.log.Warn("srflx wait returned no candidates; keeping host candidates",
				"session_id", e.id, "role", e.role,
				"elapsed_ms", time.Since(start).Milliseconds())
		}
	}
	return local
}

// candidateSummary renders address families and candidate types so a relay
// fallback can be explained from the log alone: v6-only peers against a v4-only
// host, or a missing srflx mapping, look completely different here.
func candidateSummary(candidates []signal.Candidate) string {
	v4, v6, srflx, host := 0, 0, 0, 0
	sample := make([]string, 0, 8)
	for _, c := range candidates {
		switch c.Family {
		case "ipv4":
			v4++
		case "ipv6":
			v6++
		}
		if c.Type == "srflx" {
			srflx++
		} else {
			host++
		}
		if len(sample) < 8 {
			sample = append(sample, c.Type+"/"+c.Family+"="+c.Addr)
		}
	}
	return fmt.Sprintf("v4=%d v6=%d srflx=%d host=%d [%s]",
		v4, v6, srflx, host, strings.Join(sample, " "))
}

func addrList(addrs []netip.AddrPort) string {
	out := make([]string, 0, len(addrs))
	for i, a := range addrs {
		if i >= 8 {
			break
		}
		out = append(out, a.String())
	}
	return strings.Join(out, " ")
}

func (m *Manager) probe(ctx context.Context, e *entry, candidates []signal.Candidate) ([]netip.AddrPort, error) {
	start := time.Now()
	pctx, cancel := context.WithTimeout(ctx, probeTimeout)
	defer cancel()
	m.log.Info("peer candidates", "session_id", e.id, "role", e.role,
		"count", len(candidates), "summary", candidateSummary(candidates),
		"timeout_ms", probeTimeout.Milliseconds())
	m.log.Info("probe starting", "session_id", e.id, "role", e.role,
		"started_at", start.Format(time.RFC3339Nano))
	endpoints, err := e.network.sockets.Probe(pctx, e.number, candidates, e.updates)
	duration := time.Since(start)
	if err == nil {
		m.log.Info("udp probes received", "session_id", e.id, "role", e.role,
			"candidates", len(endpoints), "endpoints", addrList(endpoints),
			"duration_ms", duration.Milliseconds())
	} else {
		m.log.Info("udp probes failed", "session_id", e.id, "role", e.role, "error", err,
			"duration_ms", duration.Milliseconds(), "candidates", len(candidates))
	}
	return endpoints, err
}

// probeWithSpray is the direct-path stage of the connect ladder:
// plain ICE probing first, then a port-window spray, then a second probe round.
// The spray only makes sense against a far side whose NAT rewrites source ports,
// which is exactly the case a plain probe cannot solve, so it runs only after
// the first round came back empty.
func (m *Manager) probeWithSpray(ctx context.Context, e *entry, candidates []signal.Candidate) ([]netip.AddrPort, error) {
	endpoints, err := m.probe(ctx, e, candidates)
	if err == nil {
		return endpoints, nil
	}
	if ctx.Err() != nil || !sprayEnabled() {
		return nil, err
	}
	sprayStart := time.Now()
	result := e.network.sockets.Spray(ctx, e.number, candidates, punch.SprayOptions{})
	m.log.Info("port spray completed", "session_id", e.id, "role", e.role,
		"windows", result.Windows, "requests", result.Requests, "packets", result.Packets,
		"failed", result.Failed, "skipped", result.Skipped,
		"duration_ms", time.Since(sprayStart).Milliseconds())
	if result.Packets == 0 {
		return nil, err
	}
	rctx, rcancel := context.WithTimeout(ctx, sprayReprobeBudget)
	defer rcancel()
	endpoints, retryErr := m.probe(rctx, e, candidates)
	if retryErr == nil {
		m.log.Info("direct path opened by port spray", "session_id", e.id, "role", e.role,
			"endpoints", addrList(endpoints),
			"spray_packets", result.Packets,
			"spray_duration_ms", result.Duration.Milliseconds())
		return endpoints, nil
	}
	return nil, retryErr
}

// sprayReprobeBudget bounds the second probe round. Once the spray has opened
// the local filter the far side answers within a round trip, so this round does
// not need the full first-round budget.
const sprayReprobeBudget = 2500 * time.Millisecond

// sprayEnabled reports whether the port-window spray stage may run.
// NYADESK_DISABLE_SPRAY=1 turns it off for diagnostics.
func sprayEnabled() bool {
	return !envFlagSet("NYADESK_DISABLE_SPRAY")
}

func envFlagSet(name string) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(name))) {
	case "", "0", "false", "no", "off":
		return false
	}
	return true
}
