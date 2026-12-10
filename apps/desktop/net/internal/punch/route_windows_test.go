package punch

import (
	"context"
	"net"
	"net/netip"
	"testing"

	"golang.org/x/sys/windows"
)

func TestChoosePhysicalDefaultRoute(t *testing.T) {
	row := func(index, metric uint32, prefix uint8) windows.MibIpForwardRow2 {
		return windows.MibIpForwardRow2{InterfaceIndex: index, Metric: metric,
			DestinationPrefix: windows.IpAddressPrefix{PrefixLength: prefix}}
	}
	routes := []windows.MibIpForwardRow2{
		row(8, 0, 0),   // TUN has a better metric, but isn't reported as hardware.
		row(9, 0, 24),  // On-link LAN route, not a default route.
		row(10, 0, 0),  // No valid unicast source address yet.
		row(31, 0, 0),  // Effective metric 10; tie with 30 but larger index.
		row(25, 20, 0), // Effective metric 25.
		row(30, 8, 0),  // Effective metric 10.
	}
	a := netip.MustParseAddr("192.0.2.4")
	adapters := map[uint32]physicalRoute{
		9: {index: 9, addr: a}, 10: {index: 10},
		31: {index: 31, metric: 10, addr: a}, 25: {index: 25, metric: 5, addr: a}, 30: {index: 30, metric: 2, addr: a},
	}
	if got, ok := choosePhysicalRoute(routes, adapters); !ok || got.index != 30 {
		t.Fatalf("chose %+v, ok=%v; want interface 30", got, ok)
	}
	if got, ok := choosePhysicalRoute(routes[:3], adapters); ok {
		t.Fatalf("chose non-default or unusable adapter: %+v", got)
	}
}

func TestUnicastInterfaceOptionByteOrder(t *testing.T) {
	if level, value := windowsUnicastOption("udp4", 0x0123); level != windows.IPPROTO_IP || uint32(value) != 0x23010000 {
		t.Fatalf("IPv4 gets level=%d value=%#x, want IP/0x23010000", level, value)
	}
	if level, value := windowsUnicastOption("udp6", 0x0123); level != windows.IPPROTO_IPV6 || uint32(value) != 0x0123 {
		t.Fatalf("IPv6 gets level=%d value=%#x, want IPv6/0x0123", level, value)
	}
}

func TestPhysicalSocketCandidates(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	for _, family := range []string{"ipv4", "ipv6"} {
		t.Run(family, func(t *testing.T) {
			socket, err := listen(family, 0, true)
			if err != nil {
				t.Skipf("no UDP socket: %v", err)
			}
			defer socket.Close()
			local := socket.conn.LocalAddr().(*net.UDPAddr).AddrPort()
			if local.Addr().IsUnspecified() {
				t.Skip("no usable hardware default route for this family")
			}

			sockets := Sockets{IPv4: socket}
			if family == "ipv6" {
				sockets = Sockets{IPv6: socket}
			}
			got := sockets.Gather(context.Background(), nil)
			if len(got) != 1 || got[0].Addr != local.String() || got[0].Family != family || got[0].Type != "host" {
				t.Fatalf("socket bound to %s advertised %+v", local, got)
			}
		})
	}
}
