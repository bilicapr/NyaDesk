package stun

import (
	"bytes"
	"context"
	"errors"
	"fmt"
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
	host, portText, err := net.SplitHostPort(server)
	if err != nil {
		return netip.AddrPort{}, err
	}
	port, err := strconv.ParseUint(portText, 10, 16)
	if err != nil || port == 0 {
		return netip.AddrPort{}, errors.New("invalid STUN port")
	}
	ips, err := net.DefaultResolver.LookupNetIP(ctx, family, host)
	if err != nil {
		return netip.AddrPort{}, err
	}
	if len(ips) == 0 {
		return netip.AddrPort{}, errors.New("no STUN server address for " + family)
	}
	remote := netip.AddrPortFrom(ips[0].Unmap(), uint16(port))
	msg, err := pion.Build(pion.TransactionID, pion.BindingRequest)
	if err != nil {
		return netip.AddrPort{}, err
	}
	replies, stop := socket.WatchSTUN(msg.TransactionID, remote)
	defer stop()
	// Retransmit the same Binding transaction if a datagram was lost.
	for _, timeout := range []time.Duration{400 * time.Millisecond, 800 * time.Millisecond, 1600 * time.Millisecond} {
		if err := ctx.Err(); err != nil {
			return netip.AddrPort{}, err
		}
		if _, err := socket.WriteTo(msg.Raw, net.UDPAddrFromAddrPort(remote)); err != nil {
			return netip.AddrPort{}, err
		}
		timer := time.NewTimer(timeout)
		select {
		case <-ctx.Done():
			timer.Stop()
			return netip.AddrPort{}, ctx.Err()
		case reply := <-replies:
			timer.Stop()
			mapped, err := ParseResponse(reply, msg.TransactionID)
			if err != nil {
				return netip.AddrPort{}, err
			}
			if (family == "ip4") != mapped.Addr().Is4() {
				return netip.AddrPort{}, errors.New("STUN mapping has the wrong address family")
			}
			return mapped, nil
		case <-timer.C:
		}
	}
	return netip.AddrPort{}, fmt.Errorf("STUN Binding response timed out from %s", remote)
}
