package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/metacubex/chi"
	MHTTP "github.com/metacubex/http"
	"github.com/metacubex/http/httptest"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/tunnel"
	"gopkg.in/yaml.v3"
)

const syntheticWalkthroughSub = `
proxies:
  - {name: "剩余流量：100GB", type: socks5, server: 127.0.0.1, port: 1080}
  - {name: "套餐到期：2099-01-01", type: socks5, server: 127.0.0.1, port: 1080}
  - {name: "官网 example.test", type: socks5, server: 127.0.0.1, port: 1080}
  - {name: "HK-A", type: socks5, server: 127.0.0.1, port: 1081, udp: true}
  - {name: "JP-B", type: socks5, server: 127.0.0.1, port: 1082, udp: true}
  - {name: "My-VPS-C", type: socks5, server: 127.0.0.1, port: 1083, udp: true}
  - {name: "Manual-D", type: socks5, server: 127.0.0.1, port: 1084, udp: false}
`

func groupNow(cfg *config.Config, name string) string {
	p, ok := cfg.Proxies[name]
	if !ok {
		return ""
	}
	if pg, ok := p.Adapter().(outboundgroup.ProxyGroup); ok {
		return pg.Now()
	}
	return p.Name()
}

// matchConfigRule mirrors Mihomo tunnel.match rule-loop semantics including
// skipping adapters whose SupportUDP() is false when matching UDP traffic.
func matchConfigRule(t *testing.T, cfg *config.Config, host string, network C.NetWork) (target string, ruleStr string) {
	t.Helper()
	for name, rp := range cfg.RuleProviders {
		if rp.Count() == 0 {
			if err := rp.Initial(); err != nil {
				t.Fatalf("rule provider %s initial failed: %v", name, err)
			}
		}
	}
	tunnel.UpdateRules(cfg.Rules, cfg.SubRules, cfg.RuleProviders)
	meta := &C.Metadata{
		Host:    host,
		NetWork: network,
		DstPort: 443,
	}
	helper := C.RuleMatchHelper{}
	for _, r := range cfg.Rules {
		matched, adapterName := r.Match(meta, helper)
		if !matched {
			continue
		}
		proxy, ok := cfg.Proxies[adapterName]
		if !ok {
			continue
		}
		if network == C.UDP && !proxy.SupportUDP() {
			continue
		}
		return adapterName, r.RuleType().String()
	}
	return "DIRECT", "FALLTHROUGH"
}

func TestSmartWalkthroughScenario(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()

	overrides := `{
		"aiPolicy": {
			"mode": "auto",
			"serviceOverrides": {
				"claude": "Manual-D"
			}
		}
	}`
	cfg, status, err := preparePlatformConfigWithStatus(syntheticWalkthroughSub, overrides)
	if err != nil {
		// Surface real parse error in test output without modifying production error redaction.
		ov := map[string]any{}
		_ = yaml.Unmarshal([]byte(syntheticWalkthroughSub), &ov)
		op, _ := parseManagedOptions(overrides)
		r, de, _, rerr := renderSmartConfig(ov, op, home)
		if rerr != nil {
			t.Fatalf("renderSmartConfig failed: %v", rerr)
		}
		enforcePlatformSecurity(r)
		buf, _ := yaml.Marshal(r)
		raw := config.DefaultRawConfig()
		if uerr := yaml.Unmarshal(buf, raw); uerr != nil {
			t.Fatalf("unmarshal raw failed: %v", uerr)
		}
		raw.DNS.NameServerPolicy = buildOrderedNameServerPolicy(de)
		_, perr := config.ParseRawConfig(raw)
		t.Fatalf("prepare smart walkthrough failed: %v (underlying: %v)", err, perr)
	}
	// Info entries filtered out: HK-A, JP-B, My-VPS-C, Manual-D => 4 usable nodes.
	if len(status.Proxies) != 4 {
		t.Fatalf("loaded proxies = %v, want 4 usable nodes", status.Proxies)
	}
	if status.AIStatus != "auto" {
		t.Fatalf("aiStatus = %q, want auto", status.AIStatus)
	}

	// Verify real Mihomo Smart group for normal auto pool ({HK-A, JP-B, My-VPS-C, Manual-D}).
	normalAutoProxy, ok := cfg.Proxies[managedNormalAutoGroup]
	if !ok {
		t.Fatalf("missing hidden smart group %s", managedNormalAutoGroup)
	}
	if _, ok := normalAutoProxy.Adapter().(*outboundgroup.Smart); !ok {
		t.Fatalf("%s is not a real Smart group", managedNormalAutoGroup)
	}

	// Inspect rendered overlay directly to assert exact membership & flags.
	rawOverlay := map[string]any{}
	if err := yaml.Unmarshal([]byte(syntheticWalkthroughSub), &rawOverlay); err != nil {
		t.Fatal(err)
	}
	opts, err := parseManagedOptions(overrides)
	if err != nil {
		t.Fatal(err)
	}
	rendered, dnsEntries, _, err := renderSmartConfig(rawOverlay, opts, home)
	if err != nil {
		t.Fatal(err)
	}
	if rendered["lgbm-auto-update"] != false {
		t.Fatalf("lgbm-auto-update must be false")
	}
	groups := rendered["proxy-groups"].([]any)
	for _, rawG := range groups {
		g := rawG.(map[string]any)
		if g["empty-fallback"] != "REJECT" {
			t.Fatalf("group %v missing empty-fallback: REJECT", g["name"])
		}
		if g["name"] == managedNormalAutoGroup {
			if g["uselightgbm"] != false || g["collectdata"] != false {
				t.Fatalf("smart group must disable uselightgbm and collectdata: %v", g)
			}
			if g["prefer-asn"] != false {
				t.Fatalf("prefer-asn must be false without offline ASN.mmdb")
			}
			proxies := g["proxies"].([]string)
			joined := strings.Join(proxies, ",")
			if joined != "HK-A,JP-B,My-VPS-C,Manual-D" {
				t.Fatalf("normal auto pool = %q, want HK-A,JP-B,My-VPS-C,Manual-D", joined)
			}
		}
		if g["name"] == managedAIGroup {
			proxies := g["proxies"].([]string)
			if len(proxies) != 1 || proxies[0] != "JP-B" {
				t.Fatalf("AI group proxies = %v, want [JP-B]", proxies)
			}
		}
		if g["name"] == managedClaudeGroup {
			proxies := g["proxies"].([]string)
			if len(proxies) != 1 || proxies[0] != "Manual-D" {
				t.Fatalf("Claude group proxies = %v, want [Manual-D]", proxies)
			}
		}
		if g["name"] == managedOpenAIGroup || g["name"] == managedGeminiGroup {
			t.Fatalf("unoverridden service group %v must not be created", g["name"])
		}
	}

	// Switch normal group to HK-A; verify ChatGPT -> AI 出口 (JP-B), Claude -> Claude (Manual-D).
	normalSel := cfg.Proxies[managedNormalGroup].Adapter().(*outboundgroup.Selector)
	if err := normalSel.Set("HK-A"); err != nil {
		t.Fatalf("failed to switch normal group to HK-A: %v", err)
	}
	if got := groupNow(cfg, managedNormalGroup); got != "HK-A" {
		t.Fatalf("normal group now = %q, want HK-A", got)
	}
	if got := groupNow(cfg, managedAIGroup); got != "JP-B" {
		t.Fatalf("AI group now = %q, want JP-B", got)
	}
	if got := groupNow(cfg, managedClaudeGroup); got != "Manual-D" {
		t.Fatalf("Claude group now = %q, want Manual-D", got)
	}

	// Real rule matching for TCP & UDP.
	target, _ := matchConfigRule(t, cfg, "api.openai.com", C.TCP)
	if target != managedAIGroup {
		t.Fatalf("OpenAI TCP routed to %q, want %q", target, managedAIGroup)
	}
	target, _ = matchConfigRule(t, cfg, "api.anthropic.com", C.TCP)
	if target != managedClaudeGroup {
		t.Fatalf("Claude TCP routed to %q, want %q", target, managedClaudeGroup)
	}
	// Manual-D is TCP-only (udp: false). Claude UDP MUST hit REJECT, never leak to normal/DIRECT.
	target, _ = matchConfigRule(t, cfg, "api.anthropic.com", C.UDP)
	if target != "REJECT" {
		t.Fatalf("Claude UDP with TCP-only Manual-D routed to %q, want REJECT", target)
	}
	// YouTube must route to normal group, not AI group.
	target, _ = matchConfigRule(t, cfg, "www.youtube.com", C.TCP)
	if target != managedNormalGroup {
		t.Fatalf("YouTube routed to %q, want %q", target, managedNormalGroup)
	}
	// Google CN must route DIRECT.
	target, _ = matchConfigRule(t, cfg, "services.googleapis.cn", C.TCP)
	if target != "DIRECT" {
		t.Fatalf("Google CN routed to %q, want DIRECT", target)
	}
	// Gemini must route to AI group.
	target, _ = matchConfigRule(t, cfg, "gemini.google.com", C.TCP)
	if target != managedAIGroup {
		t.Fatalf("Gemini routed to %q, want %q", target, managedAIGroup)
	}
	// Verify DNS policy ordering matches rules order strictly.
	wantOrder := []string{
		"+.local",
		"+.localhost",
		"rule-set:cexing-openai",
		"rule-set:cexing-anthropic",
		"rule-set:cexing-gemini",
		"rule-set:cexing-ai",
		"rule-set:cexing-google-cn",
		"rule-set:cexing-youtube",
		"rule-set:cexing-cn",
	}
	if len(dnsEntries) != len(wantOrder) {
		t.Fatalf("dnsEntries len = %d, want %d", len(dnsEntries), len(wantOrder))
	}
	for i, key := range wantOrder {
		if dnsEntries[i].key != key {
			t.Fatalf("dnsEntries[%d] = %q, want %q", i, dnsEntries[i].key, key)
		}
	}
	// Confirm parsed Mihomo DNS config preserved exact order and has no fallback.
	if len(cfg.DNS.Fallback) != 0 {
		t.Fatalf("DNS fallback must be empty, got %v", cfg.DNS.Fallback)
	}
	dnsCfg := rendered["dns"].(map[string]any)
	if dnsCfg["respect-rules"] != true || dnsCfg["prefer-h3"] != false {
		t.Fatalf("DNS respect-rules=%v prefer-h3=%v, want true/false", dnsCfg["respect-rules"], dnsCfg["prefer-h3"])
	}
	defaultNS, _ := dnsCfg["nameserver"].([]string)
	if len(defaultNS) != 2 || defaultNS[0] != "https://1.1.1.1/dns-query#"+managedNormalGroup || defaultNS[1] != "https://1.0.0.1/dns-query#"+managedNormalGroup {
		t.Fatalf("default dns.nameserver = %v, want encrypted DoH via #%s", defaultNS, managedNormalGroup)
	}
	for _, ns := range defaultNS {
		if strings.Contains(ns, "alidns") || strings.Contains(ns, "doh.pub") || strings.Contains(ns, "#DIRECT") {
			t.Fatalf("default dns.nameserver must not use domestic direct DNS: %q", ns)
		}
	}
	if _, hasFallback := dnsCfg["fallback"]; hasFallback {
		t.Fatalf("DNS fallback must not be configured")
	}
	if cfg.DNS.EnhancedMode != C.DNSFakeIP {
		t.Fatalf("DNS enhanced-mode = %v, want fake-ip", cfg.DNS.EnhancedMode)
	}
	if !cfg.Profile.StoreSelected || !cfg.Profile.StoreFakeIP {
		t.Fatalf("profile store-selected=%v store-fake-ip=%v, want true/true", cfg.Profile.StoreSelected, cfg.Profile.StoreFakeIP)
	}
	if len(cfg.DNS.NameServerPolicy) != len(wantOrder) {
		t.Fatalf("parsed NameServerPolicy len = %d, want %d", len(cfg.DNS.NameServerPolicy), len(wantOrder))
	}
}

func TestSmartMissingFixedProxyDegradesSafely(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()

	subWithoutD := `
proxies:
  - {name: "HK-A", type: socks5, server: 127.0.0.1, port: 1081}
  - {name: "JP-B", type: socks5, server: 127.0.0.1, port: 1082}
`
	overrides := `{
		"aiPolicy": {
			"mode": "auto",
			"serviceOverrides": {
				"claude": "Manual-D"
			}
		}
	}`
	cfg, status, err := preparePlatformConfigWithStatus(subWithoutD, overrides)
	if err != nil {
		t.Fatalf("missing per-service AI proxy should degrade safely, got error: %v", err)
	}
	if status.AIStatus != "needs_selection" {
		t.Fatalf("aiStatus = %q, want needs_selection", status.AIStatus)
	}
	if got := groupNow(cfg, managedClaudeGroup); got != "REJECT" {
		t.Fatalf("missing Claude override should degrade to REJECT, got %q", got)
	}
	if got := groupNow(cfg, managedAIGroup); got != "JP-B" {
		t.Fatalf("default AI group should remain JP-B, got %q", got)
	}

	fixedOverrides := `{
		"aiPolicy": {
			"mode": "fixed",
			"fixedProxy": "Missing-Node"
		}
	}`
	cfgFixed, statusFixed, err := preparePlatformConfigWithStatus(subWithoutD, fixedOverrides)
	if err != nil {
		t.Fatalf("missing AI fixedProxy should degrade safely, got error: %v", err)
	}
	if statusFixed.AIStatus != "needs_selection" {
		t.Fatalf("aiStatus = %q, want needs_selection", statusFixed.AIStatus)
	}
	if got := groupNow(cfgFixed, managedAIGroup); got != "REJECT" {
		t.Fatalf("missing fixed AI group should degrade to REJECT, got %q", got)
	}
}

func TestSmartServiceOverrideAutoIndependentOfDefault(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()

	sub := `
proxies:
  - {name: "HK-A", type: socks5, server: 127.0.0.1, port: 1081, udp: true}
  - {name: "JP-1", type: socks5, server: 127.0.0.1, port: 1082, udp: true}
  - {name: "SG-1", type: socks5, server: 127.0.0.1, port: 1083, udp: true}
`
	// Default AI is paused (REJECT), while Gemini explicitly overrides to "auto".
	cfg, status, err := preparePlatformConfigWithStatus(sub, `{"aiPolicy":{"mode":"paused","serviceOverrides":{"gemini":"auto"}}}`)
	if err != nil {
		t.Fatalf("paused default + gemini auto failed: %v", err)
	}
	if status.AIStatus != "paused" {
		t.Fatalf("aiStatus = %q, want paused", status.AIStatus)
	}
	if got := groupNow(cfg, managedAIGroup); got != "REJECT" {
		t.Fatalf("default AI group = %q, want REJECT", got)
	}
	if _, ok := cfg.Proxies[managedGeminiGroup]; !ok {
		t.Fatalf("gemini override group missing")
	}
	if got := groupNow(cfg, managedGeminiGroup); got != managedAIAutoGroup {
		t.Fatalf("Gemini group = %q, want %q", got, managedAIAutoGroup)
	}
	if target, _ := matchConfigRule(t, cfg, "gemini.google.com", C.TCP); target != managedGeminiGroup {
		t.Fatalf("Gemini TCP routed to %q, want %q", target, managedGeminiGroup)
	}
	if target, _ := matchConfigRule(t, cfg, "api.openai.com", C.TCP); target != managedAIGroup {
		t.Fatalf("OpenAI TCP routed to %q, want %q", target, managedAIGroup)
	}

	// Default AI is fixed to HK-A, while OpenAI explicitly overrides to "auto".
	cfgFixed, _, err := preparePlatformConfigWithStatus(sub, `{"aiPolicy":{"mode":"fixed","fixedProxy":"HK-A","serviceOverrides":{"openai":"auto"}}}`)
	if err != nil {
		t.Fatalf("fixed default + openai auto failed: %v", err)
	}
	if got := groupNow(cfgFixed, managedAIGroup); got != "HK-A" {
		t.Fatalf("default AI group = %q, want HK-A", got)
	}
	if got := groupNow(cfgFixed, managedOpenAIGroup); got != managedAIAutoGroup {
		t.Fatalf("OpenAI group = %q, want %q", got, managedAIAutoGroup)
	}
}

func TestSmartUnknownRegionOnlyNeedsSelection(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()

	subOnlyC := `
proxies:
  - {name: "My-VPS-C", type: socks5, server: 127.0.0.1, port: 1083, udp: true}
`
	cfg, status, err := preparePlatformConfigWithStatus(subOnlyC, `{}`)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if status.AIStatus != "needs_selection" {
		t.Fatalf("aiStatus = %q, want needs_selection", status.AIStatus)
	}
	if got := groupNow(cfg, managedNormalGroup); got != "My-VPS-C" {
		t.Fatalf("normal group = %q, want My-VPS-C", got)
	}
	if got := groupNow(cfg, managedAIGroup); got != "REJECT" {
		t.Fatalf("AI group = %q, want REJECT", got)
	}
	target, _ := matchConfigRule(t, cfg, "api.openai.com", C.TCP)
	if target != managedAIGroup {
		t.Fatalf("OpenAI routed to %q, want %q (whose leaf is REJECT)", target, managedAIGroup)
	}
	if got := groupNow(cfg, target); got != "REJECT" {
		t.Fatalf("AI leaf = %q, want REJECT", got)
	}

	// Explicit pin to unknown-region C is allowed when user trusts it.
	cfgPinned, statusPinned, err := preparePlatformConfigWithStatus(subOnlyC, `{"aiPolicy":{"mode":"fixed","fixedProxy":"My-VPS-C"}}`)
	if err != nil {
		t.Fatalf("expected explicit pin to My-VPS-C to succeed: %v", err)
	}
	if statusPinned.AIStatus != "fixed" {
		t.Fatalf("aiStatus = %q, want fixed", statusPinned.AIStatus)
	}
	if got := groupNow(cfgPinned, managedAIGroup); got != "My-VPS-C" {
		t.Fatalf("pinned AI group = %q, want My-VPS-C", got)
	}
}

func TestSmartTCPOnlyNormalUDPRejected(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()

	subTCPOnly := `
proxies:
  - {name: "JP-TCP", type: socks5, server: 127.0.0.1, port: 1082, udp: false}
`
	cfg, _, err := preparePlatformConfigWithStatus(subTCPOnly, `{}`)
	if err != nil {
		t.Fatal(err)
	}
	// Normal TCP goes to normal group; normal UDP MUST hit REJECT, never DIRECT.
	if got, _ := matchConfigRule(t, cfg, "example.org", C.TCP); got != managedNormalGroup {
		t.Fatalf("normal TCP = %q, want %q", got, managedNormalGroup)
	}
	if got, _ := matchConfigRule(t, cfg, "example.org", C.UDP); got != "REJECT" {
		t.Fatalf("normal UDP with TCP-only node = %q, want REJECT", got)
	}
}

func TestSmartManagedAndInfoFilter(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()

	nodesOnly := `
proxies:
  - {name: "免费节点 JP", type: socks5, server: 127.0.0.1, port: 1081}
  - {name: "下载节点 US", type: socks5, server: 127.0.0.1, port: 1082}
  - {name: "剩余流量 10GB", type: socks5, server: 127.0.0.1, port: 1083}
  - {name: "过期时间 2027", type: socks5, server: 127.0.0.1, port: 1084}
  - {name: "重置流量 15天", type: socks5, server: 127.0.0.1, port: 1085}
  - {name: "到期时间 2027", type: socks5, server: 127.0.0.1, port: 1086}
`
	_, status, err := preparePlatformConfigWithStatus(nodesOnly, `{}`)
	if err != nil {
		t.Fatal(err)
	}
	if len(status.Proxies) != 2 {
		t.Fatalf("loaded proxies = %v, want 2 (免费/下载 kept, info entries dropped)", status.Proxies)
	}

	// Full upstream subscription with rules, proxy-groups, rule-providers and dns
	// MUST still render into Smart-only managed groups & offline .mrs rules.
	fullConfig := `
proxies:
  - {name: "JP-1", type: socks5, server: 127.0.0.1, port: 1081, udp: true}
  - {name: "SG-1", type: socks5, server: 127.0.0.1, port: 1082, udp: true}
proxy-groups:
  - {name: "AirportMain", type: select, proxies: ["JP-1", "SG-1"]}
rule-providers:
  upstream-ads:
    type: http
    behavior: domain
    url: https://upstream.example.test/ads.yaml
rules:
  - DOMAIN-SUFFIX,upstream-leak.test,AirportMain
  - MATCH,AirportMain
dns:
  enable: true
  nameserver:
    - https://upstream-dns.example.test/dns-query
`
	// Full upstream groups, rule providers and DNS are replaced by Smart rendering.
	for _, ov := range []string{`{}`} {
		fullCfg, _, err := preparePlatformConfigWithStatus(fullConfig, ov)
		if err != nil {
			t.Fatalf("full config with overrides %s failed: %v", ov, err)
		}
		if _, leaked := fullCfg.Proxies["AirportMain"]; leaked {
			t.Fatalf("upstream proxy-group AirportMain leaked into Smart config")
		}
		if _, leaked := fullCfg.RuleProviders["upstream-ads"]; leaked {
			t.Fatalf("upstream rule-provider upstream-ads leaked into Smart config")
		}
		for _, r := range fullCfg.Rules {
			if strings.Contains(r.Payload(), "upstream-leak.test") || strings.Contains(r.Adapter(), "AirportMain") {
				t.Fatalf("upstream rule leaked into Smart config: %s -> %s", r.Payload(), r.Adapter())
			}
		}
	}

	// Per-service overrides (OpenAI -> JP-1, Gemini -> SG-1) create only requested subgroups.
	svcCfg, _, err := preparePlatformConfigWithStatus(fullConfig, `{"aiPolicy":{"mode":"auto","serviceOverrides":{"openai":"JP-1","gemini":"SG-1"}}}`)
	if err != nil {
		t.Fatalf("per-service override failed: %v", err)
	}
	if _, ok := svcCfg.Proxies[managedOpenAIGroup]; !ok {
		t.Fatalf("missing openai override group")
	}
	if _, ok := svcCfg.Proxies[managedGeminiGroup]; !ok {
		t.Fatalf("missing gemini override group")
	}
	if _, ok := svcCfg.Proxies[managedClaudeGroup]; ok {
		t.Fatalf("unoverridden Claude group must not be created")
	}
	if got := groupNow(svcCfg, managedOpenAIGroup); got != "JP-1" {
		t.Fatalf("OpenAI group = %q, want JP-1", got)
	}
	if got := groupNow(svcCfg, managedGeminiGroup); got != "SG-1" {
		t.Fatalf("Gemini group = %q, want SG-1", got)
	}

	// Config with zero usable proxy nodes / providers must be rejected.
	if _, _, err := preparePlatformConfigWithStatus(`rules: ["MATCH,DIRECT"]`, `{}`); err == nil {
		t.Fatal("expected error for config with no usable proxy nodes")
	}

	// Direct DNS override reflected in DNS settings.
	cfgDNS, _, err := preparePlatformConfigWithStatus(nodesOnly, `{"directDns":["https://223.6.6.6/dns-query"]}`)
	if err != nil {
		t.Fatal(err)
	}
	if len(cfgDNS.DNS.DirectNameServer) == 0 || cfgDNS.DNS.DirectNameServer[0].Addr != "https://223.6.6.6:443/dns-query" {
		t.Fatalf("unexpected directDns override: %+v", cfgDNS.DNS.DirectNameServer)
	}
}

func TestManagedMRSBuildCorruptionAndBoundary(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()

	specs, err := ensureManagedRuleSets(home)
	if err != nil {
		t.Fatalf("ensureManagedRuleSets failed: %v", err)
	}
	if _, err := verifyMRSFile(filepath.Join(home, specs["cexing-openai"].Path), P.Domain, ""); err != nil {
		t.Fatalf("cexing-openai.mrs verification failed: %v", err)
	}
	if _, err := verifyMRSFile(filepath.Join(home, specs["cexing-local-ip"].Path), P.IPCIDR, ""); err != nil {
		t.Fatalf("cexing-local-ip.mrs verification failed: %v", err)
	}

	// Provider path boundary: managed-rules allowed, private stores blocked.
	if err := validateProviderPath("managed-rules/cexing-openai.mrs"); err != nil {
		t.Fatalf("managed-rules path unexpectedly rejected: %v", err)
	}
	for _, blocked := range []string{"profiles-v2/current.yaml", "controller-security/secret", "diagnostics/report.json", "ui/index.html"} {
		if err := validateProviderPath(blocked); err == nil {
			t.Errorf("expected %q to be blocked by validateProviderPath", blocked)
		}
	}

	// Simulate catalogSha256 upgrade: valid existing .mrs files should rebuild atomically and refresh manifest.
	dir := filepath.Join(home, managedRulesDirName)
	initialManifest := readManagedManifest(dir)
	if initialManifest.CatalogSHA256 == "" {
		t.Fatal("expected manifest catalogSha256 to be recorded")
	}
	upgradedManifest := initialManifest
	upgradedManifest.CatalogSHA256 = "0000000000000000000000000000000000000000000000000000000000000000"
	if err := writeManagedManifest(dir, upgradedManifest); err != nil {
		t.Fatal(err)
	}
	if _, err := ensureManagedRuleSets(home); err != nil {
		t.Fatalf("expected valid .mrs refresh on catalogSha256 upgrade: %v", err)
	}
	refreshedManifest := readManagedManifest(dir)
	if refreshedManifest.CatalogSHA256 != initialManifest.CatalogSHA256 {
		t.Fatalf("catalogSha256 not refreshed: got %q, want %q", refreshedManifest.CatalogSHA256, initialManifest.CatalogSHA256)
	}

	// Corrupt a regular .mrs file and confirm it self-heals atomically from compiled-in rulecatalog.
	targetPath := filepath.Join(home, specs["cexing-openai"].Path)
	if err := os.WriteFile(targetPath, []byte("not-a-valid-mrs-file"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := preparePlatformConfigWithStatus(syntheticWalkthroughSub, `{}`); err != nil {
		t.Fatalf("expected corrupted regular .mrs ruleset to self-heal, got error: %v", err)
	}
	if _, err := verifyMRSFile(targetPath, P.Domain, ""); err != nil {
		t.Fatalf("rebuilt cexing-openai.mrs failed verification: %v", err)
	}

	// Symlinked .mrs file must still be rejected fail-closed.
	if err := os.Remove(targetPath); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/etc/hosts", targetPath); err != nil {
		t.Fatal(err)
	}
	if _, _, err := preparePlatformConfigWithStatus(syntheticWalkthroughSub, `{}`); err == nil {
		t.Fatal("expected symlinked .mrs ruleset to be rejected")
	}
}

func TestManagedStatusEndpointAuth(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()

	_, status, err := preparePlatformConfigWithStatus(syntheticWalkthroughSub, `{}`)
	if err != nil {
		t.Fatal(err)
	}
	setManagedStatus(status)

	r := chi.NewRouter()
	r.Use(func(next MHTTP.Handler) MHTTP.Handler {
		return MHTTP.HandlerFunc(func(w MHTTP.ResponseWriter, req *MHTTP.Request) {
			if req.Header.Get("Authorization") != "Bearer "+controllerSecret {
				MHTTP.Error(w, "unauthorized", MHTTP.StatusUnauthorized)
				return
			}
			next.ServeHTTP(w, req)
		})
	})
	r.Get("/ohos/managed-status", getManagedStatusHandler)

	reqUnauth := httptest.NewRequest(MHTTP.MethodGet, "/ohos/managed-status", nil)
	recUnauth := httptest.NewRecorder()
	r.ServeHTTP(recUnauth, reqUnauth)
	if recUnauth.Code != MHTTP.StatusUnauthorized {
		t.Fatalf("unauthenticated status = %d, want 401", recUnauth.Code)
	}

	reqAuth := httptest.NewRequest(MHTTP.MethodGet, "/ohos/managed-status", nil)
	reqAuth.Header.Set("Authorization", "Bearer "+controllerSecret)
	recAuth := httptest.NewRecorder()
	r.ServeHTTP(recAuth, reqAuth)
	if recAuth.Code != MHTTP.StatusOK {
		t.Fatalf("authenticated status = %d, want 200", recAuth.Code)
	}
	var got ManagedStatus
	if err := json.Unmarshal(recAuth.Body.Bytes(), &got); err != nil {
		t.Fatalf("invalid JSON response: %v", err)
	}
	if got.AIStatus != "auto" || len(got.Proxies) != 4 {
		t.Fatalf("unexpected managed-status payload: %+v", got)
	}
}

func writeAirportProvider(t *testing.T, home string) string {
	t.Helper()
	dir := filepath.Join(home, "providers")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	provider := `proxies:
  - {name: "剩余流量：500GB", type: socks5, server: 127.0.0.1, port: 1091}
  - {name: "HK-Provider", type: socks5, server: 127.0.0.1, port: 1092, udp: true}
  - {name: "JP-Provider", type: socks5, server: 127.0.0.1, port: 1093, udp: true}
  - {name: "SG-Provider", type: socks5, server: 127.0.0.1, port: 1094, udp: true}
`
	if err := os.WriteFile(filepath.Join(dir, "airport.yaml"), []byte(provider), 0o600); err != nil {
		t.Fatal(err)
	}
	return `mixed-port: 0
dns: {enable: false}
proxy-providers:
  airport:
    type: file
    path: providers/airport.yaml
    behavior: domain
`
}

func groupProxyNames(cfg *config.Config, name string) []string {
	return groupMemberNames(cfg, name)
}

func loadTestProviders(t *testing.T, cfg *config.Config, status *ManagedStatus, overrides string) {
	t.Helper()
	for _, provider := range cfg.Providers {
		if err := provider.Initial(); err != nil {
			t.Fatalf("provider initial failed: %v", err)
		}
	}
	opts, err := parseManagedOptions(overrides)
	if err != nil {
		t.Fatal(err)
	}
	*status = finalizeManagedStatus(cfg, opts, *status)
}

func TestSmartProviderOnlySubscription(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()
	text := writeAirportProvider(t, home)
	cfg, status, err := preparePlatformConfigWithStatus(text, `{}`)
	if err != nil {
		t.Fatalf("provider-only subscription failed: %v", err)
	}
	loadTestProviders(t, cfg, &status, `{}`)
	if status.AIStatus != "auto" {
		t.Fatalf("aiStatus = %q, want auto", status.AIStatus)
	}
	normalMembers := groupProxyNames(cfg, managedNormalAutoGroup)
	if !containsName(normalMembers, "JP-Provider") || !containsName(normalMembers, "HK-Provider") {
		t.Fatalf("normal auto members = %v, want provider nodes", normalMembers)
	}
	if containsName(normalMembers, "剩余流量：500GB") {
		t.Fatalf("normal auto group must exclude subscription info entries")
	}
	aiMembers := groupProxyNames(cfg, managedAIAutoGroup)
	if !containsName(aiMembers, "JP-Provider") || !containsName(aiMembers, "SG-Provider") {
		t.Fatalf("AI auto members = %v, want explicit non-HK provider nodes", aiMembers)
	}
	if containsName(aiMembers, "HK-Provider") || containsName(aiMembers, "剩余流量：500GB") {
		t.Fatalf("AI auto members = %v, must exclude HK and info entries", aiMembers)
	}
	if containsName(status.Proxies, "剩余流量：500GB") || !containsName(status.Proxies, "JP-Provider") {
		t.Fatalf("status proxies = %v, want loaded real nodes only", status.Proxies)
	}
	// Inline and provider sources share the same normal smart group.
	candidates, _, providers := extractProxiesAndProviders(map[string]any{
		"proxy-providers": map[string]any{"airport": map[string]any{"type": "file", "path": "providers/airport.yaml"}},
	})
	if len(candidates) != 0 || len(providers) != 1 {
		t.Fatalf("unexpected source extraction: %v %v", candidates, providers)
	}
}

func TestSmartMixedSubscriptionSources(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()
	text := writeAirportProvider(t, home) + `proxies:
  - {name: "剩余流量：1GB", type: socks5, server: 127.0.0.1, port: 1081}
  - {name: "US-Inline", type: socks5, server: 127.0.0.1, port: 1082, udp: true}
  - {name: "HK-Inline", type: socks5, server: 127.0.0.1, port: 1083, udp: true}
`
	cfg, status, err := preparePlatformConfigWithStatus(text, `{}`)
	if err != nil {
		t.Fatalf("mixed subscription failed: %v", err)
	}
	loadTestProviders(t, cfg, &status, `{}`)
	if status.AIStatus != "auto" {
		t.Fatalf("aiStatus = %q, want auto", status.AIStatus)
	}
	normalMembers := groupProxyNames(cfg, managedNormalAutoGroup)
	for _, want := range []string{"US-Inline", "HK-Inline", "JP-Provider"} {
		if !containsName(normalMembers, want) {
			t.Fatalf("normal auto members = %v, missing %s", normalMembers, want)
		}
	}
	if containsName(normalMembers, "剩余流量：1GB") || containsName(normalMembers, "剩余流量：500GB") {
		t.Fatalf("normal auto members = %v, must exclude inline and provider info entries", normalMembers)
	}
	aiMembers := groupProxyNames(cfg, managedAIAutoGroup)
	for _, want := range []string{"US-Inline", "JP-Provider", "SG-Provider"} {
		if !containsName(aiMembers, want) {
			t.Fatalf("AI auto members = %v, missing %s", aiMembers, want)
		}
	}
	for _, bad := range []string{"HK-Inline", "HK-Provider", "剩余流量：1GB"} {
		if containsName(aiMembers, bad) {
			t.Fatalf("AI auto members = %v, must exclude %s", aiMembers, bad)
		}
	}
}

func TestSmartFixedProviderNodeMatchAndDisappearance(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()
	text := writeAirportProvider(t, home)
	fixedOverrides := `{"aiPolicy":{"mode":"fixed","fixedProxy":"JP-Provider"}}`
	cfg, status, err := preparePlatformConfigWithStatus(text, fixedOverrides)
	if err != nil {
		t.Fatalf("fixed provider node failed: %v", err)
	}
	loadTestProviders(t, cfg, &status, fixedOverrides)
	if status.AIStatus != "fixed" {
		t.Fatalf("aiStatus = %q, want fixed", status.AIStatus)
	}
	if got := groupNow(cfg, managedAIGroup); got != "JP-Provider" {
		t.Fatalf("fixed AI group = %q, want JP-Provider", got)
	}
	missingOverrides := `{"aiPolicy":{"mode":"fixed","fixedProxy":"Gone-Node"}}`
	cfgMissing, statusMissing, err := preparePlatformConfigWithStatus(text, missingOverrides)
	if err != nil {
		t.Fatalf("missing fixed provider node must degrade safely: %v", err)
	}
	loadTestProviders(t, cfgMissing, &statusMissing, missingOverrides)
	if statusMissing.AIStatus != "needs_selection" {
		t.Fatalf("aiStatus = %q, want needs_selection", statusMissing.AIStatus)
	}
	if got := groupNow(cfgMissing, managedAIGroup); got != "REJECT" {
		t.Fatalf("missing fixed provider group = %q, want REJECT", got)
	}
}
