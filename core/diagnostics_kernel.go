package main

import (
	"encoding/json"
	"net"
	"net/url"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"gopkg.in/yaml.v3"
)

// Allowlisted topology, no YAML/headers/URL/credentials. This describes the
// wrapper raw input with platform projection applied (before Smart rendering).
func diagnosticConfigSnapshot(home, text, overrides string) map[string]any {
	s, err := getDiagnosticStore(home, "kernel")
	if err != nil {
		return map[string]any{"status": "storage_unavailable"}
	}
	text = sanitizeConfigJson(text)
	input := map[string]any{}
	if yaml.Unmarshal([]byte(text), &input) != nil {
		return map[string]any{"status": "config_unparseable"}
	}
	s.registerPrivateConfig(input)
	final := map[string]any{}
	if yaml.Unmarshal([]byte(text), &final) != nil {
		return map[string]any{"status": "config_unparseable"}
	}
	ov := map[string]any{}
	_ = json.Unmarshal([]byte(overrides), &ov)
	s.registerPrivateConfig(ov)
	applyOverrides(final, overrides)
	projectPlatformConfig(final)
	raw := config.DefaultRawConfig()
	data, _ := yaml.Marshal(final)
	if err := yaml.Unmarshal(data, raw); err != nil {
		return map[string]any{"status": "invalid_projected_field_types", "error": s.failure(err, 0)}
	}
	out := map[string]any{"status": "projected_input", "coreVersion": constant.Version, "mode": raw.Mode.String(), "mixed-port": raw.MixedPort, "allow-lan": raw.AllowLan, "log-level": raw.LogLevel.String(), "dns": map[string]any{"enable": raw.DNS.Enable, "listen": s.object(raw.DNS.Listen), "listenEndpoint": s.endpoint("tcp://" + raw.DNS.Listen), "enhanced-mode": raw.DNS.EnhancedMode.String(), "ipv6": raw.DNS.IPv6}}
	origins := map[string]string{}
	for key, setting := range map[string]string{"mode": "mode", "mixed-port": "mixedPort", "log-level": "logLevel"} {
		source := "core_default"
		if _, ok := input[key]; ok {
			source = "generated_profile"
		}
		if v, ok := ov[setting]; ok && v != "" {
			source = "host_override"
		}
		origins[key] = source
	}
	origins["allow-lan"] = "host_default_closed"
	if _, ok := ov["allowLan"].(bool); ok {
		origins["allow-lan"] = "host_override"
	}
	origins["dns.listen"] = "core_default"
	if dns, ok := input["dns"].(map[string]any); ok && dns != nil {
		origins["dns.listen"] = "platform_constraint"
	}
	origins["tun"] = "system_vpn_gvisor"
	out["sources"] = origins
	dns := out["dns"].(map[string]any)
	for key, list := range map[string][]string{"nameserver": raw.DNS.NameServer, "fallback": raw.DNS.Fallback, "default-nameserver": raw.DNS.DefaultNameserver, "proxy-server-nameserver": raw.DNS.ProxyServerNameserver, "direct-nameserver": raw.DNS.DirectNameServer} {
		values := []map[string]any{}
		for _, v := range list[:min(len(list), 32)] {
			values = append(values, s.endpoint(v))
		}
		dns[key] = values
		dns[key+"Omitted"] = max(0, len(list)-32)
	}
	for _, section := range []string{"proxies", "proxy-groups"} {
		items, _ := input[section].([]any)
		summary := []map[string]any{}
		for _, item := range items[:min(len(items), 64)] {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			row := map[string]any{}
			for _, key := range []string{"name", "server", "dialer-proxy"} {
				if v, ok := m[key].(string); ok {
					row[key] = s.object(v)
				}
			}
			for _, key := range []string{"port", "udp", "tls", "skip-cert-verify", "interval", "timeout"} {
				switch v := m[key].(type) {
				case int, bool:
					row[key] = v
				}
			}
			if v, ok := m["type"].(string); ok {
				s.enumField(row, "type", v, diagnosticProxyTypes)
			}
			for _, key := range []string{"proxies", "use"} {
				if refs, ok := m[key].([]any); ok {
					ids := []string{}
					for _, ref := range refs[:min(len(refs), 32)] {
						if v, ok := ref.(string); ok {
							ids = append(ids, s.object(v))
						}
					}
					row[key] = ids
					row[key+"Omitted"] = max(0, len(refs)-32)
				}
			}
			summary = append(summary, row)
		}
		out[section] = summary
		out[section+"Omitted"] = max(0, len(items)-64)
	}
	for _, section := range []string{"proxy-providers", "rule-providers"} {
		m, _ := input[section].(map[string]any)
		out[section+"Count"] = len(m)
	}
	rules, _ := input["rules"].([]any)
	out["ruleCount"] = len(rules)
	return out
}

func diagnosticRecordConfig(text, overrides string) {
	kernelDiagnostic("effective_config", "projected", nil, diagnosticConfigSnapshot(diagnosticKernelDirectory(), text, overrides))
}

func diagnosticStartResult(stage string, err error) {
	outcome := "success"
	if err != nil {
		outcome = "failed"
	}
	kernelDiagnostic(stage, outcome, err, nil)
}

func (s *diagnosticStore) endpoint(value string) map[string]any {
	out := map[string]any{"identity": s.object(value)}
	if !strings.Contains(value, "://") {
		value = "udp://" + value
	}
	u, err := url.Parse(value)
	if err != nil || u.Hostname() == "" {
		out["status"] = "unparsed"
		return out
	}
	s.enumField(out, "protocol", u.Scheme, "udp tcp tls https http h3 quic dhcp system")
	out["host"] = s.object(u.Hostname())
	port := u.Port()
	if port == "" {
		switch u.Scheme {
		case "https", "h3", "quic":
			port = "443"
		case "tls":
			port = "853"
		default:
			port = "53"
		}
	}
	if code, ok := diagnosticCodeValue(port); ok {
		n, e := strconv.Atoi(code)
		if e == nil && n >= 1 && n <= 65535 {
			out["port"] = code
		} else {
			out["port"] = "unknown"
		}
	} else {
		out["port"] = "unknown"
	}
	if net.ParseIP(u.Hostname()) != nil {
		out["addressKind"] = "ip"
	} else {
		out["addressKind"] = "hostname"
	}
	out["hasProxySelector"] = u.Fragment != ""
	out["hasCustomPath"] = u.Path != ""
	out["hasQuery"] = u.RawQuery != ""
	return out
}
