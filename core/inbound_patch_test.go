package main

import (
	"net"
	"net/netip"
	"sync"
	"testing"

	"github.com/metacubex/mihomo/adapter/inbound"
)

func TestInboundPolicySnapshots(t *testing.T) {
	originalSkip := inbound.SkipAuthPrefixes()
	originalAllowed := inbound.AllowedIPs()
	originalDisallowed := inbound.DisAllowedIPs()
	defer func() {
		inbound.SetSkipAuthPrefixes(originalSkip)
		inbound.SetAllowedIPs(originalAllowed)
		inbound.SetDisAllowedIPs(originalDisallowed)
	}()

	skip := []netip.Prefix{netip.MustParsePrefix("192.168.1.0/24")}
	inbound.SetSkipAuthPrefixes(skip)
	skip[0] = netip.MustParsePrefix("10.0.0.0/8")
	if !inbound.SkipAuthRemoteAddress("192.168.1.5:1234") || inbound.SkipAuthRemoteAddress("10.0.0.5:1234") {
		t.Fatal("skip-auth snapshot follows caller slice mutation")
	}
	returned := inbound.SkipAuthPrefixes()
	returned[0] = netip.MustParsePrefix("10.0.0.0/8")
	if !inbound.SkipAuthRemoteAddress("192.168.1.5:1234") {
		t.Fatal("skip-auth snapshot follows returned slice mutation")
	}

	allowed := []netip.Prefix{netip.MustParsePrefix("192.168.1.0/24")}
	disallowed := []netip.Prefix{netip.MustParsePrefix("192.168.1.9/32")}
	inbound.SetAllowedIPs(allowed)
	inbound.SetDisAllowedIPs(disallowed)
	allowed[0] = netip.MustParsePrefix("10.0.0.0/8")
	disallowed[0] = netip.MustParsePrefix("192.168.1.10/32")
	addr := &net.TCPAddr{IP: net.ParseIP("192.168.1.9"), Port: 443}
	if inbound.IsRemoteAddrDisAllowed(addr) {
		t.Fatal("disallowed address snapshot follows caller slice mutation")
	}
	other := &net.TCPAddr{IP: net.ParseIP("192.168.1.10"), Port: 443}
	if !inbound.IsRemoteAddrDisAllowed(other) {
		t.Fatal("allowed address snapshot follows caller slice mutation")
	}

	var group sync.WaitGroup
	group.Add(2)
	go func() {
		defer group.Done()
		for i := 0; i < 1000; i++ {
			inbound.SetSkipAuthPrefixes([]netip.Prefix{netip.MustParsePrefix("192.168.1.0/24")})
			inbound.SetAllowedIPs([]netip.Prefix{netip.MustParsePrefix("192.168.1.0/24")})
			inbound.SetDisAllowedIPs(nil)
		}
	}()
	go func() {
		defer group.Done()
		for i := 0; i < 1000; i++ {
			inbound.SkipAuthRemoteAddress("192.168.1.5:1234")
			inbound.SkipAuthPrefixes()
			inbound.IsRemoteAddrDisAllowed(addr)
			inbound.AllowedIPs()
			inbound.DisAllowedIPs()
		}
	}()
	group.Wait()
}
