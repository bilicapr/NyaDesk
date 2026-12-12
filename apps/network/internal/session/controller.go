package session

import (
	"context"
	"errors"
	"slices"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

func (m *Manager) offer(e *entry) {
	start := time.Now()
	m.log.Info("offer flow started", "session_id", e.id, "role", e.role, "peer", e.peer,
		"relay_enabled", e.relayEnabled, "relay_url", e.relayURL, "stun_servers", len(e.stun))
	local := m.gatherImmediateAndTrickle(e)
	m.log.Info("local candidates", "session_id", e.id, "role", e.role,
		"count", len(local), "summary", candidateSummary(local),
		"gather_ms", time.Since(start).Milliseconds())
	if len(local) == 0 {
		m.finish(e, fault(CandidatesEmpty, punch.ErrEmpty))
		return
	}
	noPasswordRequired := false
	sendStart := time.Now()
	if err := e.signaler.Send(e.ctx, e.peer, signal.Payload{
		Kind:             "offer",
		SessionID:        e.id,
		CertFingerprint:  device.CertFingerprint(m.id.Public),
		Candidates:       local,
		PasswordRequired: &noPasswordRequired,
		PairingCode:      e.pairingCode,
		FromName:         e.fromName,
		FromPlatform:     e.fromPlatform,
		FromPublicIP:     pickPublicIP(local),
		VideoCodecs:      e.videoCodecs,
	}); err != nil {
		m.log.Warn("offer send failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(sendStart).Milliseconds(), "error", err)
		m.finish(e, fault(signal.ErrorCode(err), err))
		return
	}
	m.log.Info("offer sent", "session_id", e.id, "role", e.role, "peer", e.peer,
		"candidates", len(local), "public_ip", pickPublicIP(local),
		"elapsed_ms", time.Since(sendStart).Milliseconds())
	timer := time.NewTimer(approvalTimeout + gatherTimeout + 5*time.Second)
	defer timer.Stop()
	var reply signal.Payload
	waitStart := time.Now()
	select {
	case <-e.ctx.Done():
		m.log.Debug("offer flow canceled while waiting for answer", "session_id", e.id,
			"elapsed_ms", time.Since(waitStart).Milliseconds())
		return
	case <-timer.C:
		m.log.Warn("answer wait timed out", "session_id", e.id,
			"elapsed_ms", time.Since(waitStart).Milliseconds())
		m.finish(e, fault("SIGNAL_REJECTED", errors.New("signaling answer timed out")))
		return
	case reply = <-e.answers:
		m.log.Info("answer waited", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(waitStart).Milliseconds(),
			"candidates", len(reply.Candidates), "summary", candidateSummary(reply.Candidates))
	}
	if !device.ValidFingerprint(reply.CertFingerprint) {
		m.log.Warn("answer fingerprint invalid", "session_id", e.id, "role", e.role)
		m.finish(e, fault(IdentityMismatch, quicx.ErrPeerIdentity))
		return
	}

	legacyHost := reply.VideoCodecs == nil
	decodeHEVC := slices.Contains(e.videoCodecs, codecHEVC)
	codecs := e.videoCodecs
	if !legacyHost {
		codecs = intersectVideoCodecs(reply.VideoCodecs, decodeHEVC)
		if codecs == nil {
			m.finish(e, fault("SIGNAL_REJECTED", errors.New("peer did not offer the H.264 fallback codec")))
			return
		}
	}

	var (
		c            *quic.Conn
		relayCleanup func()
		err          error
	)
	endpoints, probeErr := m.probeWithSpray(e.ctx, e, reply.Candidates)
	if probeErr == nil {
		dialStart := time.Now()
		c, err = m.dial(e, endpoints, reply.CertFingerprint)
		if err == nil {
			m.log.Info("direct quic dial succeeded", "session_id", e.id, "role", e.role,
				"remote", c.RemoteAddr().String(), "endpoints", len(endpoints),
				"elapsed_ms", time.Since(dialStart).Milliseconds())
		} else {
			m.log.Warn("direct quic dial failed", "session_id", e.id, "role", e.role,
				"endpoints", len(endpoints), "elapsed_ms", time.Since(dialStart).Milliseconds(),
				"error", err)
		}
	} else {
		m.log.Warn("probe failed; direct dial skipped", "session_id", e.id, "role", e.role,
			"error", probeErr)
		err = probeErr
	}

	// Symmetric NAT / blocked UDP fallback: transparently upgrade to end-to-end encrypted QUIC over Relay.
	if err != nil && !isIdentityMismatch(err) && e.ctx.Err() == nil && e.relayEnabled {
		if rd, ok := e.signaler.(RelayDialer); ok {
			m.log.Info("direct UDP punch/dial failed; falling back to QUIC relay", "session_id", e.id,
				"relay_url", e.relayURL, "error", err,
				"total_elapsed_ms", time.Since(start).Milliseconds())
			if rconn, rclean, rerr := m.dialViaRelay(e, rd, reply.CertFingerprint); rerr == nil {
				c = rconn
				relayCleanup = rclean
				err = nil
			} else {
				m.log.Warn("QUIC relay fallback failed", "session_id", e.id, "error", rerr,
					"total_elapsed_ms", time.Since(start).Milliseconds())
			}
		} else {
			m.log.Warn("relay fallback unavailable", "session_id", e.id,
				"reason", "signaler does not implement RelayDialer")
		}
	} else if err != nil && e.relayEnabled && e.ctx.Err() != nil {
		m.log.Debug("relay fallback skipped", "session_id", e.id, "reason", "session canceled")
	} else if err != nil && !e.relayEnabled {
		m.log.Debug("relay fallback skipped", "session_id", e.id, "reason", "relay disabled")
	}
	if err != nil {
		m.finish(e, networkFault(err))
		return
	}
	if relayCleanup != nil {
		defer func() {
			if e.link == nil {
				c.CloseWithError(0, "session ended")
				relayCleanup()
			}
		}()
	} else {
		defer c.CloseWithError(0, "session ended")
	}
	if !m.authorizing(e, c.RemoteAddr()) {
		m.log.Debug("authorization transition rejected", "session_id", e.id,
			"remote", c.RemoteAddr().String())
		if relayCleanup != nil {
			relayCleanup()
		}
		return
	}
	authStart := time.Now()
	ctx, cancel := context.WithTimeout(e.ctx, 6*time.Second)
	link, err := quicx.AuthorizeClient(ctx, c, e.id, e.password, e.viewOnly, m.log)
	cancel()
	if err != nil {
		m.log.Warn("client authorization failed", "session_id", e.id, "role", e.role,
			"elapsed_ms", time.Since(authStart).Milliseconds(), "error", err)
		if relayCleanup != nil {
			relayCleanup()
		}
		m.finish(e, fault("AUTH_FAILED", err))
		return
	}
	if legacyHost && !decodeHEVC {
		// Older hosts ignore the offer's decoder list. Use their existing
		// quality control to switch an incompatible initial stream to H.264.
		if err := link.SendControl([]byte(`{"action":"quality","codec":"h264"}`)); err != nil {
			m.log.Warn("legacy host H.264 request failed", "session_id", e.id, "error", err)
			m.finish(e, networkFault(err))
			return
		}
	}
	if relayCleanup != nil {
		link.SetCleanup(relayCleanup)
	}
	m.log.Info("session established", "session_id", e.id, "role", e.role,
		"transport", e.transport, "remote", c.RemoteAddr().String(),
		"total_elapsed_ms", time.Since(start).Milliseconds())
	m.connected(e, link, codecs)
}

func (m *Manager) dialViaRelay(e *entry, rd RelayDialer, certPin string) (*quic.Conn, func(), error) {
	start := time.Now()
	if err := e.signaler.Send(e.ctx, e.peer, signal.Payload{
		Kind:      "relay",
		SessionID: e.id,
	}); err != nil {
		m.log.Warn("relay request send failed", "session_id", e.id, "error", err,
			"elapsed_ms", time.Since(start).Milliseconds())
		return nil, nil, err
	}
	m.log.Info("relay request sent to peer", "session_id", e.id, "role", e.role, "peer", e.peer)
	// Budget covers the WebSocket relay dial plus a relayed QUIC handshake, which
	// is allowed to idle for relayHandshakeTimeout while the peer joins.
	rctx, cancel := context.WithTimeout(e.ctx, 18*time.Second)
	defer cancel()
	pc, remote, err := rd.DialRelay(rctx, e.relayURL, e.id, "client", e.peer)
	if err != nil {
		m.log.Warn("relay websocket dial failed", "session_id", e.id, "relay_url", e.relayURL,
			"elapsed_ms", time.Since(start).Milliseconds(), "error", err)
		return nil, nil, err
	}
	m.log.Info("relay websocket connected", "session_id", e.id, "role", e.role,
		"remote", remote.String(), "local", pc.LocalAddr().String(),
		"elapsed_ms", time.Since(start).Milliseconds())
	quicStart := time.Now()
	conn, cleanup, err := e.network.transport.DialPacketConn(rctx, pc, remote, e.id, quicx.PeerIdentity{
		ID:                e.peer,
		DeviceFingerprint: e.devicePin,
		CertFingerprint:   certPin,
	})
	if err != nil {
		m.log.Warn("relay QUIC handshake failed", "session_id", e.id,
			"elapsed_ms", time.Since(quicStart).Milliseconds(), "error", err)
		return nil, nil, err
	}
	m.log.Info("relay QUIC handshake completed", "session_id", e.id,
		"remote", conn.RemoteAddr().String(),
		"elapsed_ms", time.Since(quicStart).Milliseconds(),
		"total_elapsed_ms", time.Since(start).Milliseconds())
	m.mu.Lock()
	e.transport = "relay"
	m.mu.Unlock()
	return conn, cleanup, nil
}
