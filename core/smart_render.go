package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/common/orderedmap"
	"github.com/metacubex/mihomo/config"
	"gopkg.in/yaml.v3"
)

const (
	managedNormalGroup     = "国外流量"
	managedNormalAutoGroup = "自动优选"
	managedAIGroup         = "AI 出口"
	managedAIAutoGroup     = "AI 自动优选"

	managedOpenAIGroup = "OpenAI"
	managedClaudeGroup = "Claude"
	managedGeminiGroup = "Gemini"
)

// ManagedAIPolicy controls independent AI routing in Smart managed mode.
type ManagedAIPolicy struct {
	Mode             string            `json:"mode,omitempty"`             // "auto" | "fixed" | "paused"
	FixedProxy       string            `json:"fixedProxy,omitempty"`       // explicit node name when mode=="fixed"
	ServiceOverrides map[string]string `json:"serviceOverrides,omitempty"` // "openai" | "claude" | "gemini" -> node | "auto" | "paused"
}

// ManagedOptions holds optional fields carried in overridesJson.
type ManagedOptions struct {
	AIPolicy  ManagedAIPolicy `json:"aiPolicy,omitempty"`
	DirectDNS []string        `json:"directDns,omitempty"`
}

// ManagedStatus is the read-only snapshot served by GET /ohos/managed-status.
type ManagedStatus struct {
	AIStatus string   `json:"aiStatus"` // "auto" | "fixed" | "paused" | "needs_selection" | "not_applicable"
	Proxies  []string `json:"proxies"`  // loaded node names eligible for explicit selection
}

type dnsPolicyEntry struct {
	key     string
	servers []string
}

type managedRuleBinding struct {
	id         string
	ruleSet    string
	classical  []string
	target     string
	udpGuard   bool
	dnsEnabled bool
}

var (
	managedStatusMu     sync.RWMutex
	activeManagedStatus = ManagedStatus{
		AIStatus: "not_applicable",
		Proxies:  []string{},
	}
)

func getManagedStatus() ManagedStatus {
	managedStatusMu.RLock()
	defer managedStatusMu.RUnlock()
	out := activeManagedStatus
	out.Proxies = append([]string{}, activeManagedStatus.Proxies...)
	return out
}

func setManagedStatus(status ManagedStatus) {
	managedStatusMu.Lock()
	defer managedStatusMu.Unlock()
	if status.Proxies == nil {
		status.Proxies = []string{}
	}
	activeManagedStatus = status
}

func resetManagedStatus() {
	setManagedStatus(ManagedStatus{AIStatus: "not_applicable", Proxies: []string{}})
}

func parseManagedOptions(overridesJson string) (ManagedOptions, error) {
	var opts ManagedOptions
	if strings.TrimSpace(overridesJson) == "" {
		return opts, nil
	}
	raw := map[string]any{}
	if err := yaml.Unmarshal([]byte(overridesJson), &raw); err != nil {
		return opts, nil
	}
	if list, ok := raw["directDns"].([]any); ok {
		for _, item := range list {
			if s, ok := item.(string); ok {
				if trimmed := strings.TrimSpace(s); trimmed != "" {
					opts.DirectDNS = append(opts.DirectDNS, trimmed)
				}
			}
		}
	}
	if aiRaw, ok := raw["aiPolicy"].(map[string]any); ok && aiRaw != nil {
		if m, ok := aiRaw["mode"].(string); ok {
			opts.AIPolicy.Mode = strings.ToLower(strings.TrimSpace(m))
		}
		if fp, ok := aiRaw["fixedProxy"].(string); ok {
			opts.AIPolicy.FixedProxy = strings.TrimSpace(fp)
		}
		if so, ok := aiRaw["serviceOverrides"].(map[string]any); ok && so != nil {
			opts.AIPolicy.ServiceOverrides = make(map[string]string, len(so))
			for k, v := range so {
				key := strings.ToLower(strings.TrimSpace(k))
				switch key {
				case "openai", "claude", "gemini":
				default:
					return opts, fmt.Errorf("unsupported AI service override %q", key)
				}
				if s, ok := v.(string); ok {
					opts.AIPolicy.ServiceOverrides[key] = strings.TrimSpace(s)
				}
			}
		}
	}
	switch opts.AIPolicy.Mode {
	case "", "auto", "fixed", "paused":
	default:
		return opts, fmt.Errorf("invalid aiPolicy.mode %q", opts.AIPolicy.Mode)
	}
	return opts, nil
}

// isInfoEntry excludes only explicit subscription metadata entries, never real nodes
// containing words such as "免费" or "下载".
var infoEntryKeywords = []string{
	"剩余流量",
	"套餐到期",
	"官网",
	"到期时间",
	"重置流量",
	"过期时间",
	"距离下次重置",
	"流量剩余",
	"网址",
}

func isInfoEntry(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	for _, kw := range infoEntryKeywords {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	return false
}

// isHKOrUnknownRegion returns true when a node name indicates Hong Kong or no
// recognizable AI-eligible region. Matching only excludes nodes from automatic AI
// recommendations; users may still explicitly pin any trusted node.
func isHKOrUnknownRegion(name string) bool {
	if matchesRegion(name, hkMarkers, hkTokens) {
		return true
	}
	if matchesRegion(name, knownNonHKMarkers, knownNonHKTokens) {
		return false
	}
	return true
}

var hkMarkers = []string{"香港", "🇭🇰", "hong kong", "hongkong"}
var hkTokens = []string{"hk", "hkg"}

var knownNonHKMarkers = []string{
	"日本", "东京", "大阪", "🇯🇵", "japan", "tokyo", "osaka",
	"新加坡", "狮城", "🇸🇬", "singapore",
	"美国", "洛杉矶", "圣何塞", "西雅图", "纽约", "芝加哥", "达拉斯", "🇺🇸", "united states", "america", "los angeles", "san jose", "seattle", "new york",
	"台湾", "台北", "🇹🇼", "taiwan", "taipei",
	"韩国", "首尔", "🇰🇷", "korea", "seoul",
	"英国", "伦敦", "🇬🇧", "united kingdom", "britain", "london",
	"德国", "法兰克福", "🇩🇪", "germany", "frankfurt",
	"法国", "巴黎", "🇫🇷", "france", "paris",
	"荷兰", "阿姆斯特丹", "🇳🇱", "netherlands", "amsterdam",
	"加拿大", "多伦多", "温哥华", "🇨🇦", "canada", "toronto", "vancouver",
	"澳大利亚", "澳洲", "悉尼", "墨尔本", "🇦🇺", "australia", "sydney", "melbourne",
	"印度", "孟买", "🇮🇳", "india", "mumbai",
	"马来西亚", "吉隆坡", "🇲🇾", "malaysia",
	"泰国", "曼谷", "🇹🇭", "thailand",
	"越南", "河内", "胡志明", "🇻🇳", "vietnam",
	"菲律宾", "马尼拉", "🇵🇭", "philippines",
	"印尼", "印度尼西亚", "雅加达", "🇮🇩", "indonesia",
	"土耳其", "伊斯坦布尔", "🇹🇷", "turkey",
	"巴西", "圣保罗", "🇧🇷", "brazil",
	"瑞士", "苏黎世", "🇨🇭", "switzerland",
	"瑞典", "斯德哥尔摩", "🇸🇪", "sweden",
	"意大利", "米兰", "🇮🇹", "italy",
	"西班牙", "马德里", "🇪🇸", "spain",
	"波兰", "华沙", "🇵🇱", "poland",
	"爱尔兰", "都柏林", "🇮🇪", "ireland",
	"新西兰", "奥克兰", "🇳🇿", "new zealand",
	"阿根廷", "🇦🇷", "argentina",
	"墨西哥", "🇲🇽", "mexico",
	"芬兰", "赫尔辛基", "🇫🇮", "finland",
	"挪威", "奥斯陆", "🇳🇴", "norway",
	"丹麦", "哥本哈根", "🇩🇰", "denmark",
	"奥地利", "维也纳", "🇦🇹", "austria",
	"比利时", "布鲁塞尔", "🇧🇪", "belgium",
}

var knownNonHKTokens = []string{
	"jp", "jpn", "sg", "sgp", "us", "usa", "tw", "twn", "kr", "kor",
	"gb", "uk", "de", "deu", "fr", "fra", "nl", "nld", "ca", "can",
	"au", "aus", "ind", "mys", "th", "tha", "vn", "vnm",
	"ph", "phl", "idn", "tr", "tur", "br", "bra", "ch", "che",
	"se", "swe", "ita", "es", "esp", "pl", "pol", "ie", "irl",
	"nz", "nzl", "ar", "arg", "mx", "mex", "fi", "fin", "nor",
	"dk", "dnk", "aut", "bel",
}

func matchesRegion(name string, markers []string, tokens []string) bool {
	lower := strings.ToLower(name)
	for _, m := range markers {
		if strings.Contains(lower, m) {
			return true
		}
	}
	parts := strings.FieldsFunc(lower, func(r rune) bool {
		return !((r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'))
	})
	for _, p := range parts {
		for _, tok := range tokens {
			if p == tok {
				return true
			}
		}
	}
	return false
}

func extractProxiesAndProviders(overlay map[string]any) (proxies []any, names []string, providers map[string]any) {
	if rawList, ok := overlay["proxies"].([]any); ok {
		for _, item := range rawList {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			n, _ := m["name"].(string)
			n = strings.TrimSpace(n)
			if n == "" || isInfoEntry(n) {
				continue
			}
			proxies = append(proxies, m)
			names = append(names, n)
		}
	}
	if rawProv, ok := overlay["proxy-providers"].(map[string]any); ok && len(rawProv) > 0 {
		providers = rawProv
	}
	return proxies, names, providers
}

func quoteAlternation(items []string) string {
	quoted := make([]string, 0, len(items))
	for _, item := range items {
		if item != "" {
			quoted = append(quoted, regexp.QuoteMeta(item))
		}
	}
	return strings.Join(quoted, "|")
}

func boundedTokenPattern(tokens []string) string {
	if len(tokens) == 0 {
		return ""
	}
	return "(?:^|[^a-z0-9])(?:" + quoteAlternation(tokens) + ")(?:[^a-z0-9]|$)"
}

func regionFilter(markerPattern string, tokens []string) string {
	parts := make([]string, 0, 2)
	if markerPattern != "" {
		parts = append(parts, markerPattern)
	}
	if tokenPattern := boundedTokenPattern(tokens); tokenPattern != "" {
		parts = append(parts, tokenPattern)
	}
	if len(parts) == 0 {
		return ""
	}
	return "(?i)(?:" + strings.Join(parts, "|") + ")"
}

func infoExcludeFilter() string {
	markers := quoteAlternation(infoEntryKeywords)
	if markers == "" {
		return ""
	}
	return "(?i)" + markers
}

func knownNonHKFilter() string {
	return regionFilter(quoteAlternation(knownNonHKMarkers), knownNonHKTokens)
}

func hkFilter() string {
	return regionFilter(quoteAlternation(hkMarkers), hkTokens)
}

func aiExcludeFilter() string {
	parts := make([]string, 0, 2)
	if hk := hkFilter(); hk != "" {
		parts = append(parts, "(?:"+hk+")")
	}
	if info := infoExcludeFilter(); info != "" {
		parts = append(parts, "(?:"+info+")")
	}
	if len(parts) == 0 {
		return ""
	}
	return strings.Join(parts, "|")
}

func exactNameFilter(name string) string {
	return "^" + regexp.QuoteMeta(name) + "$"
}

func normalizeDirectDNS(overrides []string) (withDirect []string, plain []string) {
	defaults := []string{"https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"}
	src := overrides
	if len(src) == 0 {
		src = defaults
	}
	for _, entry := range src {
		e := strings.TrimSpace(entry)
		if e == "" {
			continue
		}
		base, _, _ := strings.Cut(e, "#")
		base = strings.TrimSpace(base)
		if base == "" {
			continue
		}
		plain = append(plain, base)
		withDirect = append(withDirect, base+"#DIRECT")
	}
	if len(withDirect) == 0 {
		return normalizeDirectDNS(nil)
	}
	return withDirect, plain
}

func buildSmartAutoGroup(name string, candidates []string, providerNames []string, filter, excludeFilter string) map[string]any {
	g := map[string]any{
		"name":             name,
		"type":             "smart",
		"url":              "https://cp.cloudflare.com/generate_204",
		"interval":         600,
		"tolerance":        50,
		"timeout":          5000,
		"max-failed-times": 3,
		"expected-status":  "204",
		"uselightgbm":      false,
		"collectdata":      false,
		"prefer-asn":       false,
		"empty-fallback":   "REJECT",
		"hidden":           true,
		"lazy":             true,
	}
	if len(candidates) > 0 {
		g["proxies"] = candidates
	}
	if len(providerNames) > 0 {
		g["use"] = providerNames
	}
	if filter != "" {
		g["filter"] = filter
	}
	if excludeFilter != "" {
		g["exclude-filter"] = excludeFilter
	}
	return g
}

func buildSmartFixedGroup(name string, target string, proxySet map[string]bool, providerNames []string) map[string]any {
	g := map[string]any{
		"name":           name,
		"type":           "select",
		"empty-fallback": "REJECT",
	}
	if target != "" && proxySet[target] {
		g["proxies"] = []string{target}
	} else if target != "" && len(providerNames) > 0 {
		g["use"] = providerNames
		g["filter"] = exactNameFilter(target)
	} else {
		g["proxies"] = []string{"REJECT"}
	}
	return g
}

func renderSmartConfig(overlay map[string]any, opts ManagedOptions, home string) (map[string]any, []dnsPolicyEntry, ManagedStatus, error) {
	ruleSpecs, err := ensureManagedRuleSets(home)
	if err != nil {
		return nil, nil, ManagedStatus{}, err
	}

	usableProxies, proxyNames, proxyProviders := extractProxiesAndProviders(overlay)
	providerNames := make([]string, 0, len(proxyProviders))
	for k := range proxyProviders {
		providerNames = append(providerNames, k)
	}
	sort.Strings(providerNames)
	if len(proxyNames) == 0 && len(providerNames) == 0 {
		return nil, nil, ManagedStatus{}, errors.New("no usable proxy nodes found in subscription")
	}

	proxySet := make(map[string]bool, len(proxyNames))
	for _, n := range proxyNames {
		proxySet[n] = true
	}
	var normalAuto []string
	var aiAuto []string
	for _, n := range proxyNames {
		normalAuto = append(normalAuto, n)
		if !isHKOrUnknownRegion(n) {
			aiAuto = append(aiAuto, n)
		}
	}

	groups := []any{}

	// 1. Normal egress group
	normalChoices := []string{}
	if len(normalAuto) > 1 || len(providerNames) > 0 {
		groups = append(groups, buildSmartAutoGroup(managedNormalAutoGroup, normalAuto, providerNames, "", infoExcludeFilter()))
		normalChoices = append(normalChoices, managedNormalAutoGroup)
		normalChoices = append(normalChoices, normalAuto...)
	} else if len(normalAuto) == 1 {
		normalChoices = append(normalChoices, normalAuto[0])
	}

	normalGroup := map[string]any{
		"name":           managedNormalGroup,
		"type":           "select",
		"empty-fallback": "REJECT",
	}
	if len(normalChoices) > 0 {
		normalGroup["proxies"] = normalChoices
	} else {
		normalGroup["proxies"] = []string{"REJECT"}
	}
	groups = append(groups, normalGroup)

	// 2. Independent AI general group
	aiMode := opts.AIPolicy.Mode
	if aiMode == "" {
		aiMode = "auto"
	}
	aiStatus := aiMode
	aiAutoGroupCreated := false
	ensureAIAutoGroup := func() ([]string, bool) {
		if len(aiAuto) > 1 || len(providerNames) > 0 {
			if !aiAutoGroupCreated {
				groups = append(groups, buildSmartAutoGroup(managedAIAutoGroup, aiAuto, providerNames, knownNonHKFilter(), aiExcludeFilter()))
				aiAutoGroupCreated = true
			}
			choices := append([]string{managedAIAutoGroup}, aiAuto...)
			return choices, len(aiAuto) > 0 || len(providerNames) > 0
		}
		if len(aiAuto) == 1 {
			return []string{aiAuto[0]}, true
		}
		return []string{"REJECT"}, false
	}

	var aiGroup map[string]any
	switch aiMode {
	case "paused":
		aiGroup = map[string]any{
			"name":           managedAIGroup,
			"type":           "select",
			"proxies":        []string{"REJECT"},
			"empty-fallback": "REJECT",
		}
		aiStatus = "paused"
	case "fixed":
		aiGroup = buildSmartFixedGroup(managedAIGroup, opts.AIPolicy.FixedProxy, proxySet, providerNames)
		aiStatus = "fixed"
	default: // "auto"
		choices, ok := ensureAIAutoGroup()
		aiGroup = map[string]any{
			"name":           managedAIGroup,
			"type":           "select",
			"proxies":        choices,
			"empty-fallback": "REJECT",
		}
		if ok {
			aiStatus = "auto"
		} else {
			aiStatus = "needs_selection"
		}
	}
	groups = append(groups, aiGroup)

	// 3. Per-service AI override groups (only created for services actually overridden)
	serviceTargets := map[string]string{
		"openai": managedAIGroup,
		"claude": managedAIGroup,
		"gemini": managedAIGroup,
	}
	serviceGroupMap := map[string]string{
		"openai": managedOpenAIGroup,
		"claude": managedClaudeGroup,
		"gemini": managedGeminiGroup,
	}
	for _, svcKey := range []string{"openai", "claude", "gemini"} {
		target, exists := opts.AIPolicy.ServiceOverrides[svcKey]
		if !exists || target == "" {
			continue
		}
		gName := serviceGroupMap[svcKey]
		if strings.EqualFold(target, "auto") {
			if aiMode == "auto" {
				// Already identical to the default AI group.
				continue
			}
			choices, ok := ensureAIAutoGroup()
			groups = append(groups, map[string]any{
				"name":           gName,
				"type":           "select",
				"proxies":        choices,
				"empty-fallback": "REJECT",
			})
			if !ok {
				aiStatus = "needs_selection"
			}
			serviceTargets[svcKey] = gName
			continue
		}
		if strings.EqualFold(target, "paused") || strings.EqualFold(target, "REJECT") {
			groups = append(groups, map[string]any{
				"name":           gName,
				"type":           "select",
				"proxies":        []string{"REJECT"},
				"empty-fallback": "REJECT",
			})
			serviceTargets[svcKey] = gName
			continue
		}
		groups = append(groups, buildSmartFixedGroup(gName, target, proxySet, providerNames))
		serviceTargets[svcKey] = gName
	}

	// 4. Rule providers (offline binary .mrs)
	ruleProviders := map[string]any{}
	for name, spec := range ruleSpecs {
		ruleProviders[name] = map[string]any{
			"type":     "file",
			"behavior": strings.ToLower(spec.Behavior.String()),
			"format":   "mrs",
			"path":     spec.Path,
		}
	}

	// 5. Single ordered source of truth for rules AND dns.nameserver-policy
	directDoH, directDoHPlain := normalizeDirectDNS(opts.DirectDNS)
	bindings := []managedRuleBinding{
		{
			id:         "openai",
			ruleSet:    "cexing-openai",
			classical:  ruleSpecs["cexing-openai"].Classical,
			target:     serviceTargets["openai"],
			udpGuard:   true,
			dnsEnabled: true,
		},
		{
			id:         "claude",
			ruleSet:    "cexing-anthropic",
			classical:  ruleSpecs["cexing-anthropic"].Classical,
			target:     serviceTargets["claude"],
			udpGuard:   true,
			dnsEnabled: true,
		},
		{
			id:         "gemini",
			ruleSet:    "cexing-gemini",
			classical:  ruleSpecs["cexing-gemini"].Classical,
			target:     serviceTargets["gemini"],
			udpGuard:   true,
			dnsEnabled: true,
		},
		{
			id:         "ai",
			ruleSet:    "cexing-ai",
			classical:  ruleSpecs["cexing-ai"].Classical,
			target:     managedAIGroup,
			udpGuard:   true,
			dnsEnabled: true,
		},
		{
			id:         "google-cn",
			ruleSet:    "cexing-google-cn",
			target:     "DIRECT",
			udpGuard:   false,
			dnsEnabled: true,
		},
		{
			id:         "youtube",
			ruleSet:    "cexing-youtube",
			target:     managedNormalGroup,
			udpGuard:   true,
			dnsEnabled: true,
		},
		{
			id:         "cn",
			ruleSet:    "cexing-cn",
			classical:  ruleSpecs["cexing-cn"].Classical,
			target:     "DIRECT",
			udpGuard:   false,
			dnsEnabled: true,
		},
	}

	rules := []string{
		"DOMAIN-SUFFIX,local,DIRECT",
		"DOMAIN-SUFFIX,localhost,DIRECT",
		"RULE-SET,cexing-local-ip,DIRECT,no-resolve",
	}
	dnsEntries := []dnsPolicyEntry{
		{key: "+.local", servers: directDoH},
		{key: "+.localhost", servers: directDoH},
	}

	for _, b := range bindings {
		rules = append(rules, fmt.Sprintf("RULE-SET,%s,%s", b.ruleSet, b.target))
		if b.udpGuard {
			rules = append(rules, fmt.Sprintf("AND,((RULE-SET,%s),(NETWORK,UDP)),REJECT", b.ruleSet))
		}
		for _, cr := range b.classical {
			rules = append(rules, fmt.Sprintf("%s,%s", cr, b.target))
			if b.udpGuard {
				rules = append(rules, fmt.Sprintf("AND,((%s),(NETWORK,UDP)),REJECT", cr))
			}
		}
		if b.dnsEnabled {
			if b.target == "DIRECT" {
				dnsEntries = append(dnsEntries, dnsPolicyEntry{
					key:     "rule-set:" + b.ruleSet,
					servers: directDoH,
				})
			} else {
				dnsEntries = append(dnsEntries, dnsPolicyEntry{
					key: "rule-set:" + b.ruleSet,
					servers: []string{
						"https://1.1.1.1/dns-query#" + b.target,
						"https://1.0.0.1/dns-query#" + b.target,
					},
				})
			}
		}
	}

	// Only append GEOIP,CN when an offline GeoIP DB is present to avoid failing offline startup.
	// Keep no-resolve so uncategorized overseas domains do not pay a synchronous proxy DoH RTT before MATCH.
	if hasOfflineGeoIP(home) {
		rules = append(rules, "GEOIP,CN,DIRECT,no-resolve")
	}

	// Final normal catch-all + non-bypassable UDP reject guard (prevents TCP-only nodes
	// from causing Mihomo's rule loop to fall through to DIRECT).
	rules = append(rules, "MATCH,"+managedNormalGroup)
	rules = append(rules, "NETWORK,UDP,REJECT")

	// 6. Build clean managed config overlay from scratch (only proxies + proxy-providers preserved).
	rendered := map[string]any{
		"mode":               "rule",
		"unified-delay":      true,
		"tcp-concurrent":     false,
		"disable-keep-alive": true,
		"lgbm-auto-update":   false,
		"find-process-mode":  "off",
		"proxies":            usableProxies,
		"proxy-groups":       groups,
		"rule-providers":     ruleProviders,
		"rules":              rules,
		"profile": map[string]any{
			"store-selected": true,
			"store-fake-ip":  true,
		},
		"sniffer": map[string]any{
			"enable":            true,
			"force-dns-mapping": false,
			"parse-pure-ip":     true,
			// Protocol ports, override-destination, and private skip-dst-address are single-sourced in applySnifferDefaults.
			"sniff": map[string]any{},
			"skip-domain": []any{
				"Mijia Cloud",
				"+.push.apple.com",
			},
		},
		"dns": map[string]any{
			"enable":                  true,
			"enhanced-mode":           "fake-ip",
			"respect-rules":           true,
			"prefer-h3":               false,
			"default-nameserver":      []string{"223.5.5.5", "119.29.29.29"},
			"proxy-server-nameserver": directDoHPlain,
			"direct-nameserver":       directDoH,
			"nameserver": []string{
				"https://1.1.1.1/dns-query#" + managedNormalGroup,
				"https://1.0.0.1/dns-query#" + managedNormalGroup,
			},
			"fake-ip-filter": []string{
				"*.lan",
				"*.local",
				"*.localhost",
				"+.home.arpa",
				"+.msftconnecttest.com",
				"+.msftncsi.com",
				"connectivitycheck.platform.hicloud.com",
				"captive.apple.com",
				"connect.rom.miui.com",
				"localhost.ptlogin2.qq.com",
				"+.weixin.qq.com",
				"+.wechat.com",
				"time.*.com",
				"ntp.*.com",
				"stun.*",
				"+.stun.*.*",
				"+.stun.*.*.*",
			},
		},
	}
	if len(proxyProviders) > 0 {
		rendered["proxy-providers"] = proxyProviders
	}
	// Carry through user-selected runtime fields that applyOverrides will enforce.
	for _, key := range []string{"ipv6", "allow-lan", "mixed-port", "log-level"} {
		if v, ok := overlay[key]; ok {
			rendered[key] = v
		}
	}

	status := ManagedStatus{AIStatus: aiStatus, Proxies: []string{}}
	return rendered, dnsEntries, status, nil
}

func hasOfflineGeoIP(home string) bool {
	if home == "" {
		return false
	}
	info, err := os.Lstat(filepath.Join(home, "geoip.metadb"))
	return err == nil && info.Mode().IsRegular() && info.Size() > 0
}

func groupMemberNames(cfg *config.Config, name string) []string {
	proxy, ok := cfg.Proxies[name]
	if !ok {
		return nil
	}
	if group, ok := proxy.Adapter().(outboundgroup.ProxyGroup); ok {
		members := group.Proxies()
		out := make([]string, 0, len(members))
		for _, member := range members {
			out = append(out, member.Name())
		}
		return out
	}
	return []string{proxy.Name()}
}

func containsName(names []string, target string) bool {
	if target == "" {
		return false
	}
	for _, name := range names {
		if name == target {
			return true
		}
	}
	return false
}

func isBuiltinProxyName(name string) bool {
	switch strings.ToUpper(name) {
	case "DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE", "COMPATIBLE", "GLOBAL":
		return true
	}
	return false
}

func aiAutoReady(cfg *config.Config, aiGroupName string) bool {
	if members := groupMemberNames(cfg, managedAIAutoGroup); len(members) > 0 {
		for _, member := range members {
			if !isBuiltinProxyName(member) {
				return true
			}
		}
		return false
	}
	for _, member := range groupMemberNames(cfg, aiGroupName) {
		if member == managedAIAutoGroup {
			continue
		}
		if !isBuiltinProxyName(member) {
			return true
		}
	}
	return false
}

// finalizeManagedStatus derives needs_selection from the applied group members
// so provider-backed subscriptions report what Mihomo actually loaded.
func finalizeManagedStatus(cfg *config.Config, opts ManagedOptions, status ManagedStatus) ManagedStatus {
	aiMode := opts.AIPolicy.Mode
	if aiMode == "" {
		aiMode = "auto"
	}
	serviceGroupMap := map[string]string{
		"openai": managedOpenAIGroup,
		"claude": managedClaudeGroup,
		"gemini": managedGeminiGroup,
	}
	needsSelection := false
	autoReady := aiAutoReady(cfg, managedAIGroup)
	for _, svcKey := range []string{"openai", "claude", "gemini"} {
		target, exists := opts.AIPolicy.ServiceOverrides[svcKey]
		if !exists || target == "" {
			continue
		}
		if strings.EqualFold(target, "auto") {
			if aiMode != "auto" && !autoReady {
				needsSelection = true
			}
			continue
		}
		if strings.EqualFold(target, "paused") || strings.EqualFold(target, "REJECT") {
			continue
		}
		if !containsName(groupMemberNames(cfg, serviceGroupMap[svcKey]), target) {
			needsSelection = true
		}
	}
	statusBase := aiMode
	switch aiMode {
	case "paused":
		statusBase = "paused"
	case "fixed":
		if !containsName(groupMemberNames(cfg, managedAIGroup), opts.AIPolicy.FixedProxy) {
			needsSelection = true
		}
		statusBase = "fixed"
	default:
		if !autoReady {
			needsSelection = true
		}
		statusBase = "auto"
	}
	if needsSelection {
		status.AIStatus = "needs_selection"
	} else {
		status.AIStatus = statusBase
	}
	names := make([]string, 0, len(cfg.Proxies))
	seen := map[string]bool{}
	addName := func(name string) {
		if name == "" || isInfoEntry(name) || isBuiltinProxyName(name) || seen[name] {
			return
		}
		if _, isGroupEntry := cfg.Proxies[name]; isGroupEntry {
			if _, isGroup := cfg.Proxies[name].Adapter().(outboundgroup.ProxyGroup); isGroup {
				return
			}
		}
		seen[name] = true
		names = append(names, name)
	}
	for name, proxy := range cfg.Proxies {
		if _, isGroup := proxy.Adapter().(outboundgroup.ProxyGroup); isGroup {
			continue
		}
		addName(name)
	}
	for _, provider := range cfg.Providers {
		for _, proxy := range provider.Proxies() {
			addName(proxy.Name())
		}
	}
	sort.Strings(names)
	status.Proxies = names
	return status
}

func buildOrderedNameServerPolicy(entries []dnsPolicyEntry) *orderedmap.OrderedMap[string, any] {
	om := orderedmap.New[string, any]()
	for _, e := range entries {
		om.Set(e.key, e.servers)
	}
	return om
}
