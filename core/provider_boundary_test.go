package main

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestProviderSchemaBoundary(t *testing.T) {
	home := t.TempDir()
	if err := coreInit(home); err != nil {
		t.Fatal(err)
	}
	defer coreStop()
	withProxyProvider := func(provider map[string]any) string {
		text, err := yaml.Marshal(map[string]any{
			"mixed-port":      0,
			"dns":             map[string]any{"enable": false},
			"proxies":         []any{map[string]any{"name": "local-node", "type": "socks5", "server": "127.0.0.1", "port": 1080}},
			"proxy-providers": map[string]any{"synthetic": provider},
		})
		if err != nil {
			t.Fatal(err)
		}
		return string(text)
	}
	for _, fields := range []string{
		"Type: http\n    Path: controller-security/secret",
		"TYPE: http\n    PATH: controller-security/secret",
		"Type: http\n    TYPE: file\n    Path: controller-security/secret",
		"type: http\n    path: providers/safe.yaml\n    Path: controller-security/secret",
		"type: http\n    path: controller-security/secret\n    Path: providers/safe.yaml",
		"Type: http\n    path: controller-security/secret",
		"type: http\n    Path: controller-security/secret",
		"type: 123\n    path: providers/safe.yaml",
		"type: http\n    path: 123",
		"type: http\n    path: null",
		"type: http\n    path: providers/safe.yaml\n    URL: http://127.0.0.1:1/alias",
	} {
		text := fmt.Sprintf("mixed-port: 0\ndns: {enable: false}\nproxies: [{name: local-node, type: socks5, server: 127.0.0.1, port: 1080}]\nproxy-providers:\n  synthetic:\n    %s\n    url: http://127.0.0.1:1/synthetic\n    behavior: domain\n", fields)
		if _, _, err := preparePlatformConfigWithStatus(text, ""); err == nil {
			t.Errorf("accepted ambiguous or unsafe proxy-providers fields %q", fields)
		}
	}
	for _, path := range []string{"ui", "ui/index.html", "Model.bin", "model.bin", "MODEL.BIN", "geoip.metadb", "GeoSite.dat", "zashboard-staging-synthetic/index.html"} {
		for _, kind := range []string{"http", "file"} {
			text := withProxyProvider(map[string]any{"Type": kind, "Path": path, "URL": "http://127.0.0.1:1/synthetic", "behavior": "domain"})
			if _, _, err := preparePlatformConfigWithStatus(text, ""); err == nil {
				t.Errorf("accepted host-owned proxy-providers %s path %q", kind, path)
			}
		}
	}
	// Subscription rule-providers never reach provider validation: Smart replaces
	// them with host-owned offline rule sets.
	for _, path := range []string{"controller-security/secret", "rules/synthetic.yaml"} {
		text, _ := yaml.Marshal(map[string]any{
			"mixed-port": 0,
			"dns":        map[string]any{"enable": false},
			"proxies":    []any{map[string]any{"name": "local-node", "type": "socks5", "server": "127.0.0.1", "port": 1080}},
			"rule-providers": map[string]any{"synthetic": map[string]any{
				"type": "http", "url": "http://127.0.0.1:1/synthetic", "path": path, "behavior": "domain",
			}},
		})
		cfg, _, err := preparePlatformConfigWithStatus(string(text), "")
		if err != nil {
			t.Fatalf("subscription rule-provider should be ignored, got %v", err)
		}
		if _, exists := cfg.RuleProviders["synthetic"]; exists {
			t.Fatalf("subscription rule-provider %q survived Smart rendering", path)
		}
	}
	if err := os.MkdirAll(filepath.Join(home, "providers"), 0o700); err != nil {
		t.Fatal(err)
	}
	fixture := "proxies: [{name: synthetic, type: direct}]\n"
	if err := os.WriteFile(filepath.Join(home, "providers", "synthetic.yaml"), []byte(fixture), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, kind := range []string{"http", "file"} {
		text := withProxyProvider(map[string]any{"Type": kind, "Path": "providers/synthetic.yaml", "URL": "http://127.0.0.1:1/synthetic", "behavior": "domain"})
		if _, _, err := preparePlatformConfigWithStatus(text, ""); err != nil {
			t.Errorf("rejected normal case-alias proxy-providers %s provider: %v", kind, err)
		}
	}
	if err := os.WriteFile(filepath.Join(home, "model.bin"), []byte("synthetic-model"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(home, "model.bin"), filepath.Join(home, "providers", "model-alias")); err != nil {
		t.Fatal(err)
	}
	if err := validateProviderPath("providers/model-alias"); err == nil {
		t.Fatal("accepted hardlink alias of case-insensitive model file")
	}
}
