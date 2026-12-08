package stun

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/netip"
	"strconv"
	"time"

	pion "github.com/pion/stun/v4"
)

// Socket registers a transaction with the one reader that owns the UDP socket.
type Socket interface {
	WriteTo([]byte, net.Addr) (int, error)
	WatchSTUN([12]byte, netip.AddrPort) (<-chan []byte, func())
}

func Transaction(p []byte) (id [12]byte, ok bool) {
	if !pion.IsMessage(p) || p[0]&0xc0 != 0 {
		return id, false
	}
	copy(id[:], p[8:20])
	return id, true
}

func ParseResponse(p []byte, id [12]byte) (netip.AddrPort, error) {
	got, ok := Transaction(p)
	if !ok || !bytes.Equal(id[:], got[:]) {
		return netip.AddrPort{}, errors.New("invalid STUN transaction")
	}
	var m pion.Message
	if err := pion.Decode(p, &m); err != nil {
		return netip.AddrPort{}, err
	}
	if m.Type != pion.BindingSuccess {
		return netip.AddrPort{}, fmt.Errorf("unexpected STUN response type %s", m.Type)
	}
	var x pion.XORMappedAddress
	if err := x.GetFrom(&m); err != nil {
		return netip.AddrPort{}, err
	}
	ip, ok := netip.AddrFromSlice(x.IP)
	if !ok || x.Port <= 0 || x.Port > 65535 {
		return netip.AddrPort{}, errors.New("invalid XOR-MAPPED-ADDRESS")
	}
	return netip.AddrPortFrom(ip.Unmap(), uint16(x.Port)), nil
}

func Query(ctx context.Context, socket Socket, family, server string) (netip.AddrPort, error) {
	log := slog.Default().With("component", "stun")
	start := time.Now()
	host, portText, err := net.SplitHostPort(server)
	if err != nil {
		log.Warn("stun server address invalid", "server", server, "family", family, "error", err)
		return netip.AddrPort{}, err
	}
	port, err := strconv.ParseUint(portText, 10, 16)
	if err != nil || port == 0 {
		log.Warn("stun server port invalid", "server", server, "family", family)
		return netip.AddrPort{}, errors.New("invalid STUN port")
	}
	log.Debug("stun query started", "server", server, "family", family)
	ips, err := net.DefaultResolver.LookupNetIP(ctx, family, host)
	if err != nil {
		log.Warn("stun resolve failed", "server", server, "family", family, "error", err,
			"elapsed_ms", time.Since(start).Milliseconds())
		return netip.AddrPort{}, err
	}
	if len(ips) == 0 {
		log.Warn("stun server has no address", "server", server, "family", family)
		return netip.AddrPort{}, errors.New("no STUN server address for " + family)
	}
	maxIPs := len(ips)
	if maxIPs > 2 {
		maxIPs = 2
	}
	log.Debug("stun server resolved", "server", server, "family", family, "addresses", len(ips),
		"tried", maxIPs)
	var lastErr error
	for _, rawIP := range ips[:maxIPs] {
		remote := netip.AddrPortFrom(rawIP.Unmap(), uint16(port))
		mapped, err := queryAddr(ctx, socket, family, remote)
		if err == nil {
			log.Info("stun mapping received", "server", server, "remote", remote.String(),
				"family", family, "mapped", mapped.String(),
				"elapsed_ms", time.Since(start).Milliseconds())
			return mapped, nil
		}
		lastErr = err
		log.Debug("stun binding attempt failed", "server", server, "remote", remote.String(),
			"family", family, "error", err, "elapsed_ms", time.Since(start).Milliseconds())
		if ctx.Err() != nil {
			break
		}
	}
	if ctx.Err() != nil {
		log.Debug("stun query canceled", "server", server, "family", family,
			"elapsed_ms", time.Since(start).Milliseconds())
	} else {
		log.Warn("stun query failed", "server", server, "family", family, "error", lastErr,
			"elapsed_ms", time.Since(start).Milliseconds())
	}
	return netip.AddrPort{}, lastErr
}

func queryAddr(ctx context.Context, socket Socket, family string, remote netip.AddrPort) (netip.AddrPort, error) {
	log := slog.Default().With("component", "stun")
	msg, err := pion.Build(pion.TransactionID, pion.BindingRequest)
	if err != nil {
		log.Warn("stun binding build failed", "remote", remote.String(), "error", err)
		return netip.AddrPort{}, err
	}
	replies, stop := socket.WatchSTUN(msg.TransactionID, remote)
	defer stop()
	// Retransmit the same Binding transaction if a datagram was lost.
	attempt := 0
	for _, timeout := range []time.Duration{250 * time.Millisecond, 500 * time.Millisecond, 1000 * time.Millisecond} {
		attempt++
		if err := ctx.Err(); err != nil {
			log.Debug("stun binding canceled", "remote", remote.String(), "attempt", attempt, "error", err)
			return netip.AddrPort{}, err
		}
		if _, err := socket.WriteTo(msg.Raw, net.UDPAddrFromAddrPort(remote)); err != nil {
			log.Warn("stun binding send failed", "remote", remote.String(), "attempt", attempt, "error", err)
			return netip.AddrPort{}, err
		}
		log.Debug("stun binding sent", "remote", remote.String(), "family", family, "attempt", attempt,
			"timeout_ms", timeout.Milliseconds(), "bytes", len(msg.Raw))
		timer := time.NewTimer(timeout)
		select {
		case <-ctx.Done():
			timer.Stop()
			log.Debug("stun binding canceled", "remote", remote.String(), "attempt", attempt)
			return netip.AddrPort{}, ctx.Err()
		case reply := <-replies:
			timer.Stop()
			mapped, err := ParseResponse(reply, msg.TransactionID)
			if err != nil {
				log.Warn("stun binding reply invalid", "remote", remote.String(), "attempt", attempt,
					"bytes", len(reply), "error", err)
				return netip.AddrPort{}, err
			}
			if (family == "ip4") != mapped.Addr().Is4() {
				log.Warn("stun mapping address family mismatch", "remote", remote.String(),
					"family", family, "mapped", mapped.String())
				return netip.AddrPort{}, errors.New("STUN mapping has the wrong address family")
			}
			log.Debug("stun binding reply", "remote", remote.String(), "mapped", mapped.String(),
				"attempt", attempt, "bytes", len(reply))
			return mapped, nil
		case <-timer.C:
			log.Debug("stun binding attempt timed out", "remote", remote.String(), "attempt", attempt,
				"timeout_ms", timeout.Milliseconds())
		}
	}
	log.Debug("stun binding retries exhausted", "remote", remote.String(), "attempts", attempt)
	return netip.AddrPort{}, fmt.Errorf("STUN Binding response timed out from %s", remote)
}

// QueryAny queries all STUN servers concurrently and returns the first valid mapping.
func QueryAny(ctx context.Context, socket Socket, family string, servers []string) (netip.AddrPort, error) {
	if len(servers) == 0 {
		return netip.AddrPort{}, errors.New("no STUN servers configured")
	}
	if len(servers) == 1 {
		return Query(ctx, socket, family, servers[0])
	}
	qctx, cancel := context.WithCancel(ctx)
	defer cancel()
	type res struct {
		addr netip.AddrPort
		err  error
	}
	ch := make(chan res, len(servers))
	for _, srv := range servers {
		go func(server string) {
			a, err := Query(qctx, socket, family, server)
			ch <- res{a, err}
		}(srv)
	}
	var lastErr error
	for range servers {
		select {
		case <-ctx.Done():
			return netip.AddrPort{}, ctx.Err()
		case r := <-ch:
			if r.err == nil && r.addr.IsValid() {
				return r.addr, nil
			}
			lastErr = r.err
		}
	}
	if lastErr == nil {
		lastErr = errors.New("all STUN queries failed")
	}
	return netip.AddrPort{}, lastErr
}
