package main

import (
	"regexp"
	"strings"
)

// Only names independently identified in public GeoSite data are eligible for
// display. A subscription can put secrets in an arbitrary category name.
var publicMissingGeoSites = map[string]bool{
	"apple-cn": true, "biliintl": true, "gfw": true, "google-cn": true,
	"httpdns": true, "sharepoint": true, "tracker": true,
	"win-extra": true, "win-spy": true, "win-update": true,
}

var missingGeoSite = regexp.MustCompile(`(?:^|: )(?:list|country code) ([a-zA-Z0-9_!.\-]{1,64}) not found in geosite\.dat$`)

// missingGeoSiteCode never returns the upstream message or an untrusted name.
func missingGeoSiteCode(err error) string {
	if err == nil {
		return ""
	}
	match := missingGeoSite.FindStringSubmatch(err.Error())
	if match == nil {
		return ""
	}
	name := strings.ToLower(match[1])
	if publicMissingGeoSites[name] {
		return "GEOSITE_MISSING:" + name
	}
	return "GEOSITE_MISSING"
}

func safeGeoSiteCode(code string) bool {
	return strings.HasPrefix(code, "GEOSITE_MISSING:") && publicMissingGeoSites[strings.TrimPrefix(code, "GEOSITE_MISSING:")]
}

// validationFailure preserves a closed host diagnostic category across the
// privacy boundary. Arbitrary validator text must stay redacted.
type validationFailure struct{ code string }

func newValidationFailure(code string) *validationFailure {
	if safeGeoSiteCode(code) {
		return &validationFailure{code: code}
	}
	switch code {
	case "GEOSITE_MISSING", "RESOURCE_MISSING", "PROVIDER_UNRESOLVED", "CONFIG_INVALID", "CORE_VALIDATION_FAILED":
		return &validationFailure{code: code}
	default:
		return &validationFailure{code: "CORE_VALIDATION_FAILED"}
	}
}

func (e *validationFailure) Error() string { return e.code }
