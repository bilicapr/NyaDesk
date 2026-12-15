package session

import (
	"context"
	"time"

	"nyadesk/net/internal/device"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

func (m *Manager) answer(e *entry, allow quicx.Permission) {
	start := time.Now()
	m.log.Info("answer flow started", "session_id", e.id, "role", e.role, "peer", e.peer,
		"allow_view", allow.View, "allow_control", allow.Control,
		"relay_enabled", e.relayEnabled, "relay_url", e.relayURL,
		"peer_candidates", len(e.initial), "peer_summary", candidateSummary(e.initial))
	local := m.gatherImmediateAndTrickle(e)
	m.log.Info("local candidates", "session_id", e.id, "role", e.role,
		"count", len(local), "summary", candidateSummary(local),
		"gather_ms", time.Since(start).Milliseconds())
	if len(local) == 0 {
		m.finish(e, fault(CandidatesEmpty, punch.ErrEmpty))
		return
	}
	peerID := quicx.PeerIdentity{ID: e.peer, DeviceFingerprint: e.devicePin, CertFingerprint: e.certPin}
	pending, stop := e.network.transport.Expect(e.id, peerID)
	defer stop()
	sendStart := time.Now()
	if err := e.signaler.Send(e.ctx, e.peer, signal.Payload{
		Kind: "answer", SessionID: e.id, CertFingerprint: device.CertFingerprint(m.id.Public), Candidates: local,
		VideoCodecs: e.videoCodecs,
	}); err != nil {
		m.log.Warn("answer send failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(sendStart).Milliseconds(), "error", err)
		m.finish(e, fault(signal.ErrorCode(err), err))
		return
	}
	m.log.Info("answer sent", "session_id", e.id, "role", e.role, "peer", e.peer,
		"candidates", len(local), "elapsed_ms", time.Since(sendStart).Milliseconds())

	// Run UDP probing in parallel with pending.Accept so an already-working direct QUIC
	// connection from the caller is accepted immediately and never killed by a missed probe.
	probeCtx, cancelProbe := context.WithCancel(e.ctx)
	defer cancelProbe()
	probeDone := make(chan error, 1)
	go func() {
		_, err := m.probeWithSpray(probeCtx, e, e.initial)
		probeDone <- err
	}()

	// The caller only falls back to the relay after its own probe round failed,
	// which is measured from the moment it received the answer — and that answer
	// can spend many seconds in a congested signaling channel (a measured session
	// took 9.9 s). Keep the expectation alive long enough that a slow caller still
	// finds a host to dial, either directly or through the relay request below.
	acceptCtx, cancelAccept := context.WithTimeout(e.ctx, hostAcceptTimeout)
	defer cancelAccept()

	h, relayClean, err := m.acceptDirectOrRelay(acceptCtx, e, pending, probeDone, cancelProbe, peerID)
	if err != nil {
		m.log.Warn("host accept failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
		m.finish(e, networkFault(err))
		return
	}
	if relayClean != nil {
		defer func() {
			if e.link == nil {
				h.Close()
				relayClean()
			}
		}()
	} else {
		defer h.Close()
	}
	if !m.authorizing(e, h.RemoteAddr()) {
		if relayClean != nil {
			relayClean()
		}
		return
	}
	authCtx, stopAuth := context.WithTimeout(e.ctx, 6*time.Second)
	authStart := time.Now()
	link, err := quicx.AuthorizeHost(authCtx, h, allow, m.password, m.localPlatform(), m.log)
	stopAuth()
	if err != nil {
		m.log.Warn("host authorization failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(authStart).Milliseconds(), "error", err)
		if relayClean != nil {
			relayClean()
		}
		m.finish(e, fault("AUTH_FAILED", err))
		return
	}
	if relayClean != nil {
		link.SetCleanup(relayClean)
	}
	m.log.Info("session established", "session_id", e.id, "role", e.role,
		"transport", e.transport, "remote", h.RemoteAddr().String(),
		"total_elapsed_ms", time.Since(start).Milliseconds())
	m.connected(e, link, e.videoCodecs)
}

func (m *Manager) acceptDirectOrRelay(
	ctx context.Context,
	e *entry,
	pending *quicx.Expected,
	probeDone <-chan error,
	cancelProbe context.CancelFunc,
	peerID quicx.PeerIdentity,
) (quicx.Handshake, func(), error) {
	type result struct {
		h     quicx.Handshake
		clean func()
		err   error
	}
	directCtx, cancelDirect := context.WithCancel(ctx)
	defer cancelDirect()
	// The relay attempt gets its own cancellable context so a waiter that
	// returns because the direct path won does not leave a relay dial running.
	relayCtx, cancelRelay := context.WithCancel(ctx)
	defer cancelRelay()
	directCh := make(chan result, 1)
	go func() {
		h, err := pending.Accept(directCtx)
		directCh <- result{h: h, err: err}
	}()

	startRelay := func() (quicx.Handshake, func(), error) {
		cancelProbe()
		rd, ok := e.signaler.(RelayDialer)
		if !ok {
			m.log.Warn("host relay accept unavailable", "session_id", e.id,
				"reason", "signaler does not implement RelayDialer")
			return quicx.Handshake{}, nil, punch.ErrTimeout
		}
		if !e.relayEnabled {
			m.log.Warn("host relay accept unavailable", "session_id", e.id, "reason", "relay disabled")
			return quicx.Handshake{}, nil, punch.ErrTimeout
		}
		start := time.Now()
		m.log.Info("host accepting session over QUIC relay", "session_id", e.id,
			"relay_url", e.relayURL, "peer", e.peer)
		rctx, rcancel := context.WithTimeout(relayCtx, 18*time.Second)
		defer rcancel()
		pc, _, err := rd.DialRelay(rctx, e.relayURL, e.id, "host", e.peer)
		if err != nil {
			m.log.Warn("host relay websocket dial failed", "session_id", e.id,
				"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
			return quicx.Handshake{}, nil, err
		}
		m.log.Info("host relay websocket connected", "session_id", e.id,
			"local", pc.LocalAddr().String(), "elapsed_ms", time.Since(start).Milliseconds())
		h, clean, err := e.network.transport.AcceptPacketConn(rctx, pc, e.id, peerID)
		if err != nil {
			m.log.Warn("host relay quic accept failed", "session_id", e.id,
				"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
			return quicx.Handshake{}, nil, err
		}
		m.log.Info("host relay quic accepted", "session_id", e.id,
			"elapsed_ms", time.Since(start).Milliseconds())
		m.mu.Lock()
		e.transport = "relay"
		m.mu.Unlock()
		return h, clean, nil
	}

	// The relay runs in the background: a direct handshake that arrives while it
	// dials still wins, and a relay that fails does not end the session — the
	// expectation has to stay open for the caller that is still probing.
	var relayCh chan result
	relayFailed := false
	tryRelay := func() {
		if relayCh != nil || !e.relayEnabled {
			return
		}
		relayCh = make(chan result, 1)
		ch := relayCh
		go func() {
			h, clean, err := startRelay()
			ch <- result{h: h, clean: clean, err: err}
		}()
	}

	// Whichever path loses the race must not leak: the winning channel is set
	// to nil when its result is consumed, so any channel still non-nil here is
	// the loser (or an attempt still in flight after cancellation). Drain it
	// asynchronously and close the handshake it produced, including the relay
	// transport cleanup. The goroutines are bounded by the buffered channels.
	defer func() {
		if directCh != nil {
			ch := directCh
			go func() {
				res := <-ch
				// Handshake is a value type with no validity probe; a nil error
				// is the contract that it carries a live connection worth closing.
				if res.err == nil {
					res.h.Close()
				}
			}()
		}
		if relayCh != nil {
			ch := relayCh
			go func() {
				res := <-ch
				if res.err == nil {
					res.h.Close()
					if res.clean != nil {
						res.clean()
					}
				}
			}()
		}
	}()

	probeFailed := false
	var probeErr error
	relayReq := e.relayReq
	for {
		select {
		case res := <-directCh:
			directCh = nil
			if res.err == nil {
				cancelProbe()
				m.log.Info("host accepted direct quic handshake", "session_id", e.id,
					"remote", res.h.RemoteAddr().String())
				return res.h, nil, nil
			}
			m.log.Debug("host direct accept failed", "session_id", e.id, "error", res.err,
				"probe_failed", probeFailed)
			if isIdentityMismatch(res.err) {
				m.log.Warn("host direct accept stopped", "session_id", e.id,
					"reason", "peer identity mismatch")
				return quicx.Handshake{}, nil, res.err
			}
			if probeFailed {
				// The caller may still be probing; hold the expectation open.
				tryRelay()
				continue
			}
			return quicx.Handshake{}, nil, res.err
		case <-relayReq:
			// Caller explicitly requested relay fallback after direct UDP failed.
			m.log.Info("host received relay request; switching to relay", "session_id", e.id)
			relayReq = nil
			tryRelay()
		case res := <-relayCh:
			relayCh = nil
			if res.err == nil {
				cancelDirect()
				return res.h, res.clean, nil
			}
			relayFailed = true
			m.log.Warn("host relay fallback failed; still waiting for a direct handshake",
				"session_id", e.id, "error", res.err)
		case err := <-probeDone:
			probeDone = nil
			if err != nil {
				m.log.Warn("host probe failed", "session_id", e.id, "error", err,
					"relay_enabled", e.relayEnabled)
				probeFailed = true
				probeErr = err
				tryRelay()
				continue
			}
			m.log.Info("host probe completed", "session_id", e.id)
		case <-ctx.Done():
			cancelDirect()
			cancelProbe()
			m.log.Info("host accept deadline", "session_id", e.id, "probe_error", probeErr,
				"relay_failed", relayFailed, "context_error", ctx.Err())
			if probeErr != nil {
				return quicx.Handshake{}, nil, probeErr
			}
			return quicx.Handshake{}, nil, ctx.Err()
		}
	}
}
