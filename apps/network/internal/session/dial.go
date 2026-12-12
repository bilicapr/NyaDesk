package session

import (
	"context"
	"errors"
	"net/netip"
	"nyadesk/net/internal/ipc"
	"time"

	quic "github.com/quic-go/quic-go"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/quicx"
)

// Happy Eyeballs QUIC dialing: starts IPv6 immediately and staggers IPv4 after 250ms
// so PMTU blackholes on IPv6 never stall connection setup for 2 full seconds.
func (m *Manager) dial(e *entry, endpoints []netip.AddrPort, pin string) (*quic.Conn, error) {
	if len(endpoints) == 0 {
		m.log.Warn("dial skipped", "session_id", e.id, "role", e.role, "reason", "no probe endpoints")
		return nil, punch.ErrEmpty
	}
	var v6, v4 []netip.AddrPort
	for _, a := range endpoints {
		if a.Addr().Is6() {
			v6 = append(v6, a)
		} else {
			v4 = append(v4, a)
		}
	}
	m.log.Info("happy eyeballs dial starting", "session_id", e.id, "role", e.role,
		"endpoints", len(endpoints), "ipv6", len(v6), "ipv4", len(v4),
		"v6_list", addrList(v6), "v4_list", addrList(v4), "stagger_ms", 250)
	peer := quicx.PeerIdentity{ID: e.peer, DeviceFingerprint: e.devicePin, CertFingerprint: pin}
	ctx, cancel := context.WithTimeout(e.ctx, 8*time.Second)
	defer cancel()

	// Single family: dial in order.
	if len(v6) == 0 || len(v4) == 0 {
		c, err := m.dialSequential(ctx, e, endpoints, peer)
		if err != nil {
			m.log.Info("sequential dial finished", "session_id", e.id, "role", e.role,
				"endpoints", len(endpoints), "error", err)
		}
		return c, err
	}

	type dialRes struct {
		conn *quic.Conn
		err  error
	}
	raceCtx, stopRace := context.WithCancel(ctx)
	defer stopRace()
	resCh := make(chan dialRes, 2)
	go func() {
		c, err := m.dialSequential(raceCtx, e, v6, peer)
		resCh <- dialRes{c, err}
	}()
	stagger := time.NewTimer(250 * time.Millisecond)
	defer stagger.Stop()
	v4Started := false
	startV4 := func() {
		if v4Started {
			return
		}
		v4Started = true
		m.log.Debug("happy eyeballs starting ipv4 branch", "session_id", e.id, "endpoints", len(v4),
			"v4_list", addrList(v4))
		go func() {
			c, err := m.dialSequential(raceCtx, e, v4, peer)
			resCh <- dialRes{c, err}
		}()
	}

	var firstErr error
	pending := 1
	for pending > 0 {
		select {
		case <-stagger.C:
			startV4()
			pending++
		case r := <-resCh:
			pending--
			if r.err == nil && r.conn != nil {
				stopRace()
				m.log.Info("happy eyeballs winner", "session_id", e.id, "remote", r.conn.RemoteAddr().String())
				// Drain loser asynchronously if still running so it closes cleanly.
				if pending > 0 {
					go func() {
						if other := <-resCh; other.conn != nil {
							m.log.Debug("happy eyeballs loser closed", "session_id", e.id,
								"remote", other.conn.RemoteAddr().String())
							other.conn.CloseWithError(0, "happy eyeballs lost race")
						}
					}()
				}
				return r.conn, nil
			}
			if isIdentityMismatch(r.err) {
				stopRace()
				m.log.Warn("happy eyeballs stopped", "session_id", e.id, "reason", "peer identity mismatch")
				return nil, quicx.ErrPeerIdentity
			}
			if firstErr == nil {
				firstErr = r.err
			}
			m.log.Debug("happy eyeballs branch failed", "session_id", e.id, "error", r.err)
			if !v4Started {
				stagger.Stop()
				startV4()
				pending++
			}
		case <-ctx.Done():
			stopRace()
			m.log.Info("happy eyeballs context done", "session_id", e.id,
				"first_error", firstErr, "context_error", ctx.Err())
			if firstErr != nil {
				return nil, firstErr
			}
			return nil, ctx.Err()
		}
	}
	return nil, firstErr
}

func (m *Manager) dialSequential(ctx context.Context, e *entry, endpoints []netip.AddrPort, peer quicx.PeerIdentity) (*quic.Conn, error) {
	var last error
	for i, addr := range endpoints {
		start := time.Now()
		attempt, stop := context.WithTimeout(ctx, 2*time.Second)
		c, err := e.network.transport.Dial(attempt, addr, e.id, peer)
		stop()
		if err == nil {
			m.log.Info("sequential dial connected", "session_id", e.id, "addr", addr.String(),
				"attempt", i+1, "of", len(endpoints), "elapsed_ms", time.Since(start).Milliseconds())
			return c, nil
		}
		m.log.Debug("sequential dial attempt failed", "session_id", e.id, "addr", addr.String(),
			"attempt", i+1, "of", len(endpoints), "elapsed_ms", time.Since(start).Milliseconds(),
			"error", err)
		if isIdentityMismatch(err) {
			m.log.Warn("sequential dial stopped", "session_id", e.id, "addr", addr.String(),
				"reason", "peer identity mismatch")
			return nil, quicx.ErrPeerIdentity
		}
		last = err
		if ctx.Err() != nil {
			m.log.Debug("sequential dial canceled", "session_id", e.id, "addr", addr.String(),
				"error", ctx.Err())
			break
		}
	}
	return nil, last
}

func isIdentityMismatch(err error) bool {
	if errors.Is(err, quicx.ErrPeerIdentity) {
		return true
	}
	var qerr *quic.TransportError
	// QUIC maps VerifyPeerCertificate failure to the TLS bad_certificate alert.
	return errors.As(err, &qerr) && qerr.ErrorCode == 0x12a
}

func networkFault(err error) *ipc.Fault {
	switch {
	case errors.Is(err, punch.ErrEmpty):
		return fault(CandidatesEmpty, err)
	case errors.Is(err, punch.ErrTimeout):
		return fault(ProbeTimeout, err)
	case isIdentityMismatch(err):
		return fault(IdentityMismatch, err)
	default:
		return fault(HandshakeFailed, err)
	}
}
