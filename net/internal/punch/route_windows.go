package punch

import (
	"context"
	"errors"
	"fmt"
	"math/bits"
	"net"
	"net/netip"
	"strconv"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	// Winsock's IP_UNICAST_IF and IPV6_UNICAST_IF are both option 31.
	unicastInterfaceOption = 31
	// First bit of MIB_IF_ROW2.InterfaceAndOperStatusFlags.
	hardwareInterfaceFlag = 0x1
)

type physicalRoute struct {
	index, metric uint32
	name          string
	addr          netip.Addr
}

// choosePhysicalRoute filters out virtual adapters (even if they have a lower
// route metric), interfaces without a usable source address, and empty routes.
// The source address used for binding is also the host candidate we advertise.
func choosePhysicalRoute(routes []windows.MibIpForwardRow2, adapters map[uint32]physicalRoute) (physicalRoute, bool) {
	var best physicalRoute
	var bestMetric uint64
	for _, row := range routes {
		a, ok := adapters[row.InterfaceIndex]
		if !ok || !a.addr.IsValid() || row.DestinationPrefix.PrefixLength != 0 || row.Loopback != 0 {
			continue
		}
		metric := uint64(a.metric) + uint64(row.Metric)
		if best.index == 0 || metric < bestMetric || (metric == bestMetric && a.index < best.index) {
			best, bestMetric = a, metric
		}
	}
	return best, best.index != 0
}

func physicalDefaultRoute(family uint16) (physicalRoute, error) {
	// IP Helper returns a snapshot; it does not modify the routing table.
	var table *windows.MibIpForwardTable2
	if err := windows.GetIpForwardTable2(family, &table); err != nil {
		return physicalRoute{}, fmt.Errorf("read default routes: %w", err)
	}
	defer windows.FreeMibTable(unsafe.Pointer(table))
	rows := table.Rows()
	adapters := make(map[uint32]physicalRoute)
	for _, route := range rows {
		idx := route.InterfaceIndex
		if idx == 0 || route.DestinationPrefix.PrefixLength != 0 || route.Loopback != 0 {
			continue
		}
		if _, seen := adapters[idx]; seen {
			continue
		}
		adapters[idx] = physicalRoute{}
		// A MAC address alone is insufficient: VMware/Hyper-V/overlay NICs
		// can also have one. Require the OS to report actual hardware.
		row := windows.MibIfRow2{InterfaceIndex: idx}
		if err := windows.GetIfEntry2Ex(windows.MibIfEntryNormalWithoutStatistics, &row); err != nil ||
			row.OperStatus != windows.IfOperStatusUp || row.InterfaceAndOperStatusFlags&hardwareInterfaceFlag == 0 ||
			row.Type == windows.IF_TYPE_TUNNEL || row.Type == windows.IF_TYPE_SOFTWARE_LOOPBACK {
			continue
		}
		iface := windows.MibIpInterfaceRow{Family: family, InterfaceIndex: idx}
		if err := windows.GetIpInterfaceEntry(&iface); err != nil || iface.Connected == 0 || iface.DisableDefaultRoutes != 0 {
			continue
		}
		adapters[idx] = physicalRoute{index: idx, metric: iface.Metric, name: windows.UTF16ToString(row.Alias[:])}
	}
	if len(adapters) == 0 {
		return physicalRoute{}, errors.New("no default gateway for address family")
	}

	// Use Windows' family-specific index and ignore anycast, tentative,
	// deprecated and SkipAsSource addresses when picking a local IP.
	var addresses *windows.MibUnicastIpAddressTable
	if err := windows.GetUnicastIpAddressTable(family, &addresses); err != nil {
		return physicalRoute{}, fmt.Errorf("read physical interface addresses: %w", err)
	}
	defer windows.FreeMibTable(unsafe.Pointer(addresses))
	for _, row := range unsafe.Slice(&addresses.Table[0], addresses.NumEntries) {
		a := adapters[row.InterfaceIndex]
		if a.index == 0 || row.SkipAsSource != 0 || row.DadState != windows.IpDadStatePreferred {
			continue
		}
		var ip netip.Addr
		switch row.Address.Family {
		case windows.AF_INET:
			ip = netip.AddrFrom4((*windows.RawSockaddrInet4)(unsafe.Pointer(&row.Address)).Addr)
		case windows.AF_INET6:
			ip = netip.AddrFrom16(row.Address.Addr)
		}
		if ip.Is4In6() || !ip.IsGlobalUnicast() || (family == windows.AF_INET) != ip.Is4() {
			continue
		}
		// Prefer a publicly routable IPv6 address over ULA when both exist.
		if !a.addr.IsValid() || (a.addr.IsPrivate() && !ip.IsPrivate()) {
			a.addr = ip
			adapters[row.InterfaceIndex] = a
		}
	}
	if route, ok := choosePhysicalRoute(rows, adapters); ok {
		return route, nil
	}
	return physicalRoute{}, errors.New("no active hardware interface with a default route and a usable address")
}

func windowsUnicastOption(network string, index uint32) (level, value int) {
	if network == "udp6" {
		return windows.IPPROTO_IPV6, int(index) // IPv6 expects host byte order.
	}
	// All supported Windows architectures are little-endian; IPv4 expects
	// the interface index in network byte order.
	return windows.IPPROTO_IP, int(bits.ReverseBytes32(index))
}

func listenOnPhysicalInterface(network string, port int) (*net.UDPConn, string, uint32, error) {
	family := uint16(windows.AF_INET)
	if network == "udp6" {
		family = windows.AF_INET6
	}
	route, err := physicalDefaultRoute(family)
	if err != nil {
		return nil, "", 0, err
	}
	level, value := windowsUnicastOption(network, route.index)
	cfg := net.ListenConfig{Control: func(_, _ string, raw syscall.RawConn) error {
		var optErr error
		if err := raw.Control(func(fd uintptr) {
			optErr = windows.SetsockoptInt(windows.Handle(fd), level, unicastInterfaceOption, value)
		}); err != nil {
			return err
		}
		return optErr
	}}
	conn, err := cfg.ListenPacket(context.Background(), network, net.JoinHostPort(route.addr.String(), strconv.Itoa(port)))
	if err != nil {
		return nil, "", 0, fmt.Errorf("bind interface %s (%d): %w", route.name, route.index, err)
	}
	return conn.(*net.UDPConn), route.name, route.index, nil
}
