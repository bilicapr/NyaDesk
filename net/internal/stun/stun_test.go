package stun

import (
	"net"
	"net/netip"
	"testing"

	pion "github.com/pion/stun/v4"
)

func TestParseBindingResponse(t *testing.T) {
	for _, want := range []netip.AddrPort{netip.MustParseAddrPort("192.0.2.1:43210"), netip.MustParseAddrPort("[2001:db8::7]:4242")} {
		t.Run(want.String(), func(t *testing.T) {
			id := [12]byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
			msg, err := pion.Build(pion.NewTransactionIDSetter(id), pion.BindingSuccess, pion.XORMappedAddress{IP: net.IP(want.Addr().AsSlice()), Port: int(want.Port())})
			if err != nil {
				t.Fatal(err)
			}
			if got, err := ParseResponse(msg.Raw, id); err != nil || got != want {
				t.Fatalf("mapping = %v (%v)", got, err)
			}
			if _, err := ParseResponse(msg.Raw, [12]byte{0}); err == nil {
				t.Fatal("accepted wrong transaction")
			}
			if _, err := ParseResponse(msg.Raw[:len(msg.Raw)-1], id); err == nil {
				t.Fatal("accepted truncated response")
			}
			request, err := pion.Build(pion.NewTransactionIDSetter(id), pion.BindingRequest)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := ParseResponse(request.Raw, id); err == nil {
				t.Fatal("accepted Binding request as a response")
			}
		})
	}
}
