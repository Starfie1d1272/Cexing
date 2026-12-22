// Package rulecatalog contains pinned, offline public service classifications.
// Generated domain data is MIT licensed; see third_party/routing-rules.
package rulecatalog

import (
	_ "embed"
	"encoding/json"
)

//go:embed data/domains.json
var domainsJSON []byte
var domains = func() map[string][]string {
	var data map[string][]string
	if err := json.Unmarshal(domainsJSON, &data); err != nil {
		panic("invalid bundled public rules")
	}
	return data
}()

func Rules(id string) []string { return append([]string(nil), domains[id]...) }
