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
	Behavior  P.RuleBehavior
	Path      string // relative to homeDir, e.g. "managed-rules/cexing-openai.mrs"
	Classical []string
}

type managedRuleSetManifest struct {
	Version int               `json:"version"`
	Files   map[string]string `json:"files"` // fileName -> hex sha256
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

// ensureManagedRuleSets installs the fixed upstream offline assets and verifies
// existing .mrs files on disk. Checksums are compared to the embedded pin;
// bad regular files self-heal atomically; unsafe file types (symlinks,
// non-regular files, unreadable paths) fail closed.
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

	artifacts, err := rulecatalog.FixedArtifacts()
	if err != nil {
		return nil, errors.New("mrs: invalid offline artifact manifest")
	}
	specs := make(map[string]managedRuleSetSpec, len(artifacts))
	for name, artifact := range artifacts {
		behavior := P.Domain
		if artifact.Behavior == P.IPCIDR.String() {
			behavior = P.IPCIDR
		}
		fileName := name + ".mrs"
		fullPath := filepath.Join(dir, fileName)
		if info, statErr := os.Lstat(fullPath); statErr == nil {
			if !info.Mode().IsRegular() {
				return nil, fmt.Errorf("managed ruleset %s unsafe file type", name)
			}
		} else if !os.IsNotExist(statErr) {
			return nil, fmt.Errorf("managed ruleset %s unavailable", name)
		}
		if _, err := verifyMRSFile(fullPath, behavior, artifact.SHA256); err != nil {
			data, err := rulecatalog.FixedMRSBytes(name, artifact)
			if err != nil {
				return nil, err
			}
			if _, err := verifyMRSBytes(data, behavior); err != nil {
				return nil, fmt.Errorf("invalid embedded managed ruleset %s: %w", name, err)
			}
			if err := writeFileAtomic(fullPath, data, 0o600); err != nil {
				return nil, fmt.Errorf("managed ruleset %s write failed: %w", name, err)
			}
		}
		if manifest.Files[fileName] != artifact.SHA256 {
			manifest.Files[fileName] = artifact.SHA256
			manifestDirty = true
		}
		specs[name] = managedRuleSetSpec{
			Behavior:  behavior,
			Path:      filepath.ToSlash(filepath.Join(managedRulesDirName, fileName)),
			Classical: artifact.Classical,
		}
	}

	if manifestDirty {
		if err := writeManagedManifest(dir, manifest); err != nil {
			return nil, fmt.Errorf("managed ruleset manifest write failed: %w", err)
		}
	}
	return specs, nil
}
