package rulecatalog

import (
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
)

//go:embed data/mrs/*
var fixedMRS embed.FS

type Artifact struct {
	SHA256    string   `json:"sha256"`
	Behavior  string   `json:"behavior"`
	Bytes     int      `json:"bytes"`
	Classical []string `json:"classical,omitempty"`
}

func FixedArtifacts() (map[string]Artifact, error) {
	data, err := fixedMRS.ReadFile("data/mrs/manifest.json")
	if err != nil {
		return nil, err
	}
	var result map[string]Artifact
	if err := json.Unmarshal(data, &result); err != nil {
		return nil, err
	}
	if len(result) == 0 {
		return nil, errors.New("mrs: empty offline rule catalog")
	}
	return result, nil
}

func FixedMRSBytes(name string, artifact Artifact) ([]byte, error) {
	raw, err := fixedMRS.ReadFile("data/mrs/" + name + ".mrs")
	if err != nil {
		return nil, err
	}
	check := sha256.Sum256(raw)
	if len(raw) != artifact.Bytes || hex.EncodeToString(check[:]) != artifact.SHA256 {
		return nil, errors.New("mrs: embedded artifact differs from its reviewed digest")
	}
	return raw, nil
}
