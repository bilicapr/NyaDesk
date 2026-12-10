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
		_, err := m.probe(probeCtx, e, e.initial)
		probeDone <- err
	}()

	acceptCtx, cancelAccept := context.WithTimeout(e.ctx, 12*time.Second)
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
	type directRes struct {
		h   quicx.Handshake
		err error
	}
	directCtx, cancelDirect := context.WithCancel(ctx)
	defer cancelDirect()
	directCh := make(chan directRes, 1)
	go func() {
		h, err := pending.Accept(directCtx)
		directCh <- directRes{h, err}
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
		rctx, rcancel := context.WithTimeout(ctx, 10*time.Second)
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
		cancelDirect()
		m.mu.Lock()
		e.transport = "relay"
		m.mu.Unlock()
		return h, clean, nil
	}

	probeFailed := false
	var probeErr error
	for {
		select {
		case res := <-directCh:
			cancelProbe()
			if res.err == nil {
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
			if probeFailed && e.relayEnabled {
				return startRelay()
			}
			return quicx.Handshake{}, nil, res.err
		case <-e.relayReq:
			// Caller explicitly requested relay fallback after direct UDP failed.
			m.log.Info("host received relay request; switching to relay", "session_id", e.id)
			return startRelay()
		case err := <-probeDone:
			probeDone = nil
			if err != nil {
				m.log.Warn("host probe failed", "session_id", e.id, "error", err,
					"relay_enabled", e.relayEnabled)
				probeFailed = true
				probeErr = err
				// Wait briefly for either a direct QUIC handshake (asymmetric probe)
				// or caller's explicit "relay" signal before giving up.
				if !e.relayEnabled {
					// Give asymmetric direct QUIC 1.5s to arrive even if reverse probe missed.
					waitTimer := time.NewTimer(1500 * time.Millisecond)
					select {
					case res := <-directCh:
						waitTimer.Stop()
						m.log.Info("host asymmetric direct accept finished", "session_id", e.id,
							"error", res.err)
						return res.h, nil, res.err
					case <-waitTimer.C:
						m.log.Warn("host asymmetric direct accept timed out", "session_id", e.id,
							"wait_ms", 1500)
						cancelDirect()
						return quicx.Handshake{}, nil, probeErr
					case <-ctx.Done():
						waitTimer.Stop()
						m.log.Debug("host accept canceled during asymmetric wait", "session_id", e.id)
						cancelDirect()
						return quicx.Handshake{}, nil, probeErr
					}
				}
			} else {
				m.log.Info("host probe completed", "session_id", e.id)
			}
		case <-ctx.Done():
			cancelDirect()
			cancelProbe()
			m.log.Info("host accept deadline", "session_id", e.id, "probe_error", probeErr,
				"context_error", ctx.Err())
			if probeErr != nil {
				return quicx.Handshake{}, nil, probeErr
			}
			return quicx.Handshake{}, nil, ctx.Err()
		}
	}
}
