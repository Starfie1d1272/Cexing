package main

import (
	"errors"
	"strings"

	"github.com/metacubex/mihomo/config"
	"gopkg.in/yaml.v3"
)

// prepareRawPlatformConfigForTest exercises platform security projection,
// listener normalization, provider path checks, and overrides directly without
// Smart subscription rendering (which always strips upstream rules/groups/dns).
func prepareRawPlatformConfigForTest(text, overrides string) (*config.Config, error) {
	return parseRawPlatformConfigForTest(text, overrides, true)
}

func parseRawPlatformConfigForTest(text, overrides string, runtime bool) (*config.Config, error) {
	if runtime && controllerSecret == "" {
		return nil, errors.New("controller: credential unavailable")
	}
	if len(text) > maxConfigBytes {
		return nil, errors.New("configuration exceeds size limit")
	}
	overlay := map[string]any{}
	if err := yaml.Unmarshal([]byte(sanitizeConfigJson(text)), &overlay); err != nil || overlay == nil {
		return nil, errors.New("mihomoStartTun: parse configJson failed; reimport UTF-8 YAML")
	}
	if listeners, ok := overlay["listeners"].([]any); ok {
		for _, item := range listeners {
			if listener, ok := item.(map[string]any); ok {
				if kind, ok := listener["type"].(string); ok && strings.EqualFold(kind, "tun") {
					return nil, errors.New("platform prohibits additional TUN listeners")
				}
			}
		}
	}
	return compilePlatformConfig(overlay, nil, overrides, runtime)
}
