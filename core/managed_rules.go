package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"core/rulecatalog"

	"github.com/klauspost/compress/zstd"
	"github.com/metacubex/mihomo/component/trie"
	P "github.com/metacubex/mihomo/constant/provider"
	RP "github.com/metacubex/mihomo/rules/provider"
)

const managedRulesDirName = "managed-rules"
const managedRulesManifestFile = "manifest.json"

// managedRuleSetSpec describes a single compiled offline .mrs ruleset and any
// residual classical rules (e.g. DOMAIN-REGEX) that MRS cannot represent.
type managedRuleSetSpec struct {
	Name      string
	Behavior  P.RuleBehavior
	FileName  string
	Path      string // relative to homeDir, e.g. "managed-rules/cexing-openai.mrs"
	Classical []string
}

type managedRuleSetManifest struct {
	Version       int               `json:"version"`
	CatalogSHA256 string            `json:"catalogSha256,omitempty"`
	Files         map[string]string `json:"files"` // fileName -> hex sha256
}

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

// Offline minimal Google CN domains so Google CN direct routing works without geosite.dat.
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

// compileMRSBytes compiles text domain or ipcidr lines into a native Mihomo MRSv1 binary.
func compileMRSBytes(lines []string, behavior P.RuleBehavior) ([]byte, error) {
	if len(lines) == 0 {
		return nil, errors.New("mrs: empty rule list")
	}
	text := strings.Join(lines, "\n") + "\n"
	var buf bytes.Buffer
	if err := RP.ConvertToMrs([]byte(text), behavior, P.TextRule, &buf); err != nil {
		return nil, fmt.Errorf("mrs: compile failed: %w", err)
	}
	data := buf.Bytes()
	if _, err := verifyMRSBytes(data, behavior); err != nil {
		return nil, err
	}
	return data, nil
}

// verifyMRSBytes validates the real MRSv1 binary header, behavior byte, entry count,
// reserved extra length, and decodes the domain/ipcidr payload.
func verifyMRSBytes(data []byte, expectedBehavior P.RuleBehavior) (int, error) {
	if len(data) == 0 {
		return 0, errors.New("mrs: empty file")
	}
	reader, err := zstd.NewReader(bytes.NewReader(data))
	if err != nil {
		return 0, errors.New("mrs: invalid zstd stream")
	}
	defer reader.Close()

	var header [4]byte
	if _, err := io.ReadFull(reader, header[:]); err != nil {
		return 0, errors.New("mrs: truncated header")
	}
	if header != RP.MrsMagicBytes {
		return 0, errors.New("mrs: invalid magic bytes")
	}

	var behavior [1]byte
	if _, err := io.ReadFull(reader, behavior[:]); err != nil {
		return 0, errors.New("mrs: truncated behavior")
	}
	if behavior[0] != expectedBehavior.Byte() {
		return 0, errors.New("mrs: behavior mismatch")
	}

	var count int64
	if err := binary.Read(reader, binary.BigEndian, &count); err != nil {
		return 0, errors.New("mrs: truncated count")
	}
	if count <= 0 {
		return 0, errors.New("mrs: empty entry count")
	}

	var extraLen int64
	if err := binary.Read(reader, binary.BigEndian, &extraLen); err != nil {
		return 0, errors.New("mrs: truncated extra length")
	}
	if extraLen < 0 || extraLen > 1<<20 {
		return 0, errors.New("mrs: invalid extra length")
	}
	if extraLen > 0 {
		if _, err := io.CopyN(io.Discard, reader, extraLen); err != nil {
			return 0, errors.New("mrs: truncated extra data")
		}
	}

	switch expectedBehavior {
	case P.Domain:
		ds, err := trie.ReadDomainSetBin(reader)
		if err != nil || ds == nil {
			return 0, errors.New("mrs: invalid domain payload")
		}
	case P.IPCIDR:
		// Read and ensure non-empty binary payload is intact through EOF.
		payload, err := io.ReadAll(io.LimitReader(reader, 16*1024*1024+1))
		if err != nil || len(payload) == 0 || len(payload) > 16*1024*1024 {
			return 0, errors.New("mrs: invalid ipcidr payload")
		}
		if len(payload) < 1 || payload[0] != 1 {
			return 0, errors.New("mrs: unsupported ipcidr version")
		}
	default:
		return 0, errors.New("mrs: unsupported behavior")
	}
	return int(count), nil
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func verifyMRSFile(path string, expectedBehavior P.RuleBehavior, expectedSHA string) (int, error) {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode()&os.ModeSymlink != 0 {
		return 0, errors.New("mrs: file unavailable or unsafe")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return 0, errors.New("mrs: read failed")
	}
	if expectedSHA != "" && sha256Hex(data) != expectedSHA {
		return 0, errors.New("mrs: checksum mismatch")
	}
	return verifyMRSBytes(data, expectedBehavior)
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, ".tmp-mrs-*")
	if err != nil {
		return err
	}
	temp := f.Name()
	defer os.Remove(temp)
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Chmod(perm); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(temp, path)
}

func readManagedManifest(dir string) managedRuleSetManifest {
	m := managedRuleSetManifest{Version: 1, Files: map[string]string{}}
	data, err := os.ReadFile(filepath.Join(dir, managedRulesManifestFile))
	if err != nil {
		return m
	}
	_ = json.Unmarshal(data, &m)
	if m.Files == nil {
		m.Files = map[string]string{}
	}
	return m
}

func writeManagedManifest(dir string, m managedRuleSetManifest) error {
	data, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(filepath.Join(dir, managedRulesManifestFile), data, 0o600)
}

// ensureManagedRuleSets builds missing offline .mrs files from pinned rulecatalog
// MIT data and strictly verifies any existing .mrs files on disk. If an existing
// critical ruleset is corrupted or fails checksum verification, an error is returned
// so the candidate configuration is rejected.
func ensureManagedRuleSets(home string) (map[string]managedRuleSetSpec, error) {
	if home == "" {
		return nil, errors.New("mrs: empty home directory")
	}
	dir := filepath.Join(home, managedRulesDirName)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, errors.New("mrs: cannot create managed rules directory")
	}
	manifest := readManagedManifest(dir)
	manifestDirty := false

	type buildDef struct {
		name      string
		fileName  string
		behavior  P.RuleBehavior
		lines     []string
		classical []string
	}

	openaiMRS, openaiClassical := splitCatalogRules(rulecatalog.Rules("openai"))
	anthropicMRS, anthropicClassical := splitCatalogRules(rulecatalog.Rules("anthropic"))
	geminiMRS, geminiClassical := splitCatalogRules(rulecatalog.Rules("google-deepmind"))
	aiMRS, aiClassical := splitCatalogRules(rulecatalog.Rules("category-ai-!cn"))
	cnMRS, cnClassical := splitCatalogRules(rulecatalog.Rules("geolocation-cn"))

	defs := []buildDef{
		{
			name:     "cexing-local-ip",
			fileName: "cexing-local-ip.mrs",
			behavior: P.IPCIDR,
			lines:    managedLocalIPCIDRs,
		},
		{
			name:      "cexing-openai",
			fileName:  "cexing-openai.mrs",
			behavior:  P.Domain,
			lines:     openaiMRS,
			classical: openaiClassical,
		},
		{
			name:      "cexing-anthropic",
			fileName:  "cexing-anthropic.mrs",
			behavior:  P.Domain,
			lines:     anthropicMRS,
			classical: anthropicClassical,
		},
		{
			name:      "cexing-gemini",
			fileName:  "cexing-gemini.mrs",
			behavior:  P.Domain,
			lines:     geminiMRS,
			classical: geminiClassical,
		},
		{
			name:      "cexing-ai",
			fileName:  "cexing-ai.mrs",
			behavior:  P.Domain,
			lines:     aiMRS,
			classical: aiClassical,
		},
		{
			name:     "cexing-google-cn",
			fileName: "cexing-google-cn.mrs",
			behavior: P.Domain,
			lines:    prefixDomains(managedGoogleCNDomains),
		},
		{
			name:     "cexing-youtube",
			fileName: "cexing-youtube.mrs",
			behavior: P.Domain,
			lines:    prefixDomains(managedYouTubeDomains),
		},
		{
			name:      "cexing-cn",
			fileName:  "cexing-cn.mrs",
			behavior:  P.Domain,
			lines:     cnMRS,
			classical: cnClassical,
		},
	}

	catalogHash := sha256.New()
	for _, def := range defs {
		_, _ = fmt.Fprintf(catalogHash, "%s\x00%d\x00", def.name, def.behavior.Byte())
		for _, line := range def.lines {
			_, _ = io.WriteString(catalogHash, line)
			_, _ = catalogHash.Write([]byte{'\n'})
		}
		_, _ = catalogHash.Write([]byte{0})
		for _, cr := range def.classical {
			_, _ = io.WriteString(catalogHash, cr)
			_, _ = catalogHash.Write([]byte{'\n'})
		}
		_, _ = catalogHash.Write([]byte{0, 0})
	}
	currentCatalogSHA := hex.EncodeToString(catalogHash.Sum(nil))
	catalogChanged := manifest.CatalogSHA256 != currentCatalogSHA

	specs := make(map[string]managedRuleSetSpec, len(defs))
	for _, def := range defs {
		fullPath := filepath.Join(dir, def.fileName)
		if info, statErr := os.Lstat(fullPath); statErr == nil {
			// Refuse symlinks or non-regular files to preserve sandbox filesystem boundary.
			if !info.Mode().IsRegular() || info.Mode()&os.ModeSymlink != 0 {
				return nil, fmt.Errorf("managed ruleset %s unsafe file type", def.name)
			}
			expectedSHA := manifest.Files[def.fileName]
			_, verifyErr := verifyMRSFile(fullPath, def.behavior, expectedSHA)
			if verifyErr != nil || catalogChanged {
				// Self-heal corrupted/truncated .mrs files or catalog upgrades from trusted compiled-in rulecatalog.
				data, err := compileMRSBytes(def.lines, def.behavior)
				if err != nil {
					return nil, fmt.Errorf("managed ruleset %s rebuild failed: %w", def.name, err)
				}
				if err := writeFileAtomic(fullPath, data, 0o600); err != nil {
					return nil, fmt.Errorf("managed ruleset %s write failed: %w", def.name, err)
				}
				manifest.Files[def.fileName] = sha256Hex(data)
				manifestDirty = true
			}
		} else if os.IsNotExist(statErr) {
			data, err := compileMRSBytes(def.lines, def.behavior)
			if err != nil {
				return nil, fmt.Errorf("managed ruleset %s build failed: %w", def.name, err)
			}
			if err := writeFileAtomic(fullPath, data, 0o600); err != nil {
				return nil, fmt.Errorf("managed ruleset %s write failed: %w", def.name, err)
			}
			manifest.Files[def.fileName] = sha256Hex(data)
			manifestDirty = true
		} else {
			return nil, fmt.Errorf("managed ruleset %s unavailable", def.name)
		}
		specs[def.name] = managedRuleSetSpec{
			Name:      def.name,
			Behavior:  def.behavior,
			FileName:  def.fileName,
			Path:      filepath.ToSlash(filepath.Join(managedRulesDirName, def.fileName)),
			Classical: def.classical,
		}
	}
	if catalogChanged {
		manifest.CatalogSHA256 = currentCatalogSHA
		manifestDirty = true
	}
	if manifestDirty {
		if err := writeManagedManifest(dir, manifest); err != nil {
			return nil, fmt.Errorf("managed ruleset manifest write failed: %w", err)
		}
	}
	return specs, nil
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
