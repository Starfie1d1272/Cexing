package main

import (
	"github.com/metacubex/mihomo/constant"
	"net/netip"
	"testing"
)

func TestSystemTunNetworkContract(t *testing.T) {
	for _, enabled := range []bool{false, true} {
		opts := defaultTunOptions(37, enabled)
		if opts.MTU != 1400 || opts.FileDescriptor != 37 || opts.AutoRoute || opts.AutoDetectInterface || opts.Stack != constant.TunGvisor {
			t.Fatal("system-fd ownership, matching MTU or gVisor changed")
		}
		if len(opts.Inet4Address) != 1 || opts.Inet4Address[0] != netip.MustParsePrefix("172.19.0.1/30") {
			t.Fatal("IPv4 regression")
		}
		if enabled {
			if len(opts.Inet6Address) != 1 || opts.Inet6Address[0] != netip.MustParsePrefix("fdfe:dcba:9876::1/126") ||
				len(opts.DNSHijack) != 3 || opts.DNSHijack[0] != "any:53" || opts.DNSHijack[1] != "tcp://any:53" || opts.DNSHijack[2] != "[::]:53" {
				t.Fatal("incomplete dual stack")
			}
		} else if len(opts.Inet6Address) != 0 || len(opts.DNSHijack) != 2 || opts.DNSHijack[0] != "any:53" || opts.DNSHijack[1] != "tcp://any:53" {
			t.Fatal("IPv6 survives disabled mode")
		}
		if err := coreInit(t.TempDir()); err != nil {
			t.Fatal(err)
		}
		overrides := `{"mixedPort":0,"ipv6":false}`
		if enabled {
			overrides = `{"mixedPort":0,"ipv6":true}`
		}
		cfg, _, err := preparePlatformConfigWithStatus("ipv6: true\ndns: {enable: true, ipv6: false, nameserver: [1.1.1.1]}\nproxies: [{name: local-node, type: socks5, server: 127.0.0.1, port: 1080}]\n", overrides)
		if err != nil {
			t.Fatal(err)
		}
		if cfg.General.IPv6 != enabled || cfg.DNS.IPv6 != enabled {
			t.Fatal("host, DNS and core disagree")
		}
		coreStop()
	}
	// Offline previews and REST reload both preserve the established system TUN.
	enabled := true
	tunIPv6Snapshot.Store(&enabled)
	defer tunIPv6Snapshot.Store(nil)
	if err := coreInit(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	defer coreStop()
	cfg, _, err := preparePlatformConfigWithStatus("ipv6: false\ndns: {enable: false}\nproxies: [{name: local-node, type: socks5, server: 127.0.0.1, port: 1080}]\n", `{"ipv6":false,"mixedPort":0}`)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.General.IPv6 != true || cfg.DNS.IPv6 != true {
		t.Fatal("reload changed system network snapshot")
	}
}
