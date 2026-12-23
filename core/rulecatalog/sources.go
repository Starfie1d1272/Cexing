package rulecatalog

import (
	P "github.com/metacubex/mihomo/constant/provider"
	"strings"
)

// Offline minimal LAN/private IPv4 & IPv6 CIDRs compiled to MRS ipcidr.
var managedLocalIPCIDRs = []string{
	"0.0.0.0/8",
	"10.0.0.0/8",
	"100.64.0.0/10",
	"127.0.0.0/8",
	"169.254.0.0/16",
	"172.16.0.0/12",
	"192.0.0.0/24",
	"192.0.2.0/24",
	"192.88.99.0/24",
	"192.168.0.0/16",
	"198.18.0.0/15",
	"198.51.100.0/24",
	"203.0.113.0/24",
	"224.0.0.0/4",
	"240.0.0.0/4",
	"255.255.255.255/32",
	"::1/128",
	"fc00::/7",
	"fe80::/10",
	"ff00::/8",
}

// Offline minimal Google CN domains so Google CN direct routing works without remote geosite data.
var managedGoogleCNDomains = []string{
	"services.googleapis.cn",
	"xn--ngstr-lra8j.com",
	"googleapis.cn",
	"gstatic.cn",
	"gvt1-cn.com",
	"gvt2-cn.com",
	"gvt3-cn.com",
	"google.cn",
	"googlecnapps.cn",
	"googleapps-cn.com",
	"google-analytics-cn.com",
	"googletagmanager-cn.com",
	"recaptcha-cn.net",
}

// Offline minimal YouTube domains so YouTube stays on normal egress before broad Google rules.
var managedYouTubeDomains = []string{
	"youtube.com",
	"youtu.be",
	"ytimg.com",
	"googlevideo.com",
	"ggpht.com",
	"youtube-nocookie.com",
	"youtubei.googleapis.com",
	"yt3.ggpht.com",
}

// splitCatalogRules partitions rulecatalog entries into MRS domain expressions
// and residual classical rules that MRS cannot encode (e.g. DOMAIN-REGEX).
func splitCatalogRules(entries []string) (mrsDomains []string, classical []string) {
	seen := map[string]bool{}
	for _, entry := range entries {
		entry = strings.TrimSpace(entry)
		if entry == "" {
			continue
		}
		kind, payload, ok := strings.Cut(entry, ",")
		if !ok {
			continue
		}
		payload = strings.TrimSpace(payload)
		if payload == "" {
			continue
		}
		switch kind {
		case "DOMAIN":
			if !strings.ContainsRune(payload, '/') && !seen[payload] {
				seen[payload] = true
				mrsDomains = append(mrsDomains, payload)
			}
		case "DOMAIN-SUFFIX":
			d := "+." + strings.TrimPrefix(payload, ".")
			if !strings.ContainsRune(payload, '/') && !seen[d] {
				seen[d] = true
				mrsDomains = append(mrsDomains, d)
			}
		case "DOMAIN-REGEX", "DOMAIN-KEYWORD":
			classical = append(classical, entry)
		default:
			classical = append(classical, entry)
		}
	}
	return mrsDomains, classical
}

func prefixDomains(domains []string) []string {
	out := make([]string, 0, len(domains))
	for _, d := range domains {
		d = strings.TrimSpace(strings.TrimPrefix(d, "."))
		if d != "" {
			out = append(out, "+."+d)
		}
	}
	return out
}

type Definition struct {
	Name      string
	Behavior  P.RuleBehavior
	Lines     []string
	Classical []string
}

func Definitions(cnIP []string) []Definition {
	openaiMRS, openaiClassical := splitCatalogRules(Rules("openai"))
	anthropicMRS, anthropicClassical := splitCatalogRules(Rules("anthropic"))
	geminiMRS, geminiClassical := splitCatalogRules(Rules("google-deepmind"))
	aiMRS, aiClassical := splitCatalogRules(Rules("category-ai-!cn"))
	cnMRS, cnClassical := splitCatalogRules(Rules("cn"))

	return []Definition{
		{
			Name:     "cexing-local-ip",
			Behavior: P.IPCIDR,
			Lines:    managedLocalIPCIDRs,
		},
		{
			Name:      "cexing-openai",
			Behavior:  P.Domain,
			Lines:     openaiMRS,
			Classical: openaiClassical,
		},
		{
			Name:      "cexing-anthropic",
			Behavior:  P.Domain,
			Lines:     anthropicMRS,
			Classical: anthropicClassical,
		},
		{
			Name:      "cexing-gemini",
			Behavior:  P.Domain,
			Lines:     geminiMRS,
			Classical: geminiClassical,
		},
		{
			Name:      "cexing-ai",
			Behavior:  P.Domain,
			Lines:     aiMRS,
			Classical: aiClassical,
		},
		{
			Name:     "cexing-google-cn",
			Behavior: P.Domain,
			Lines:    prefixDomains(managedGoogleCNDomains),
		},
		{
			Name:     "cexing-youtube",
			Behavior: P.Domain,
			Lines:    prefixDomains(managedYouTubeDomains),
		},
		{
			Name:      "cexing-cn",
			Behavior:  P.Domain,
			Lines:     cnMRS,
			Classical: cnClassical,
		},

		{Name: "cexing-cn-ip", Behavior: P.IPCIDR, Lines: cnIP},
	}
}
