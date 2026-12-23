// Command buildmrs reproduces Cexing's pinned offline MRS assets from tracked input.
package main

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strings"

	"core/rulecatalog"

	P "github.com/metacubex/mihomo/constant/provider"
	RP "github.com/metacubex/mihomo/rules/provider"
)

func cidrs(path string, ipv4 bool) ([]string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	z, err := gzip.NewReader(f)
	if err != nil {
		return nil, err
	}
	defer z.Close()
	var result []string
	sc := bufio.NewScanner(z)
	for sc.Scan() {
		text := strings.TrimSpace(sc.Text())
		if text == "" || strings.HasPrefix(text, "#") {
			continue
		}
		p, err := netip.ParsePrefix(text)
		if err != nil || p.Addr().Is4() != ipv4 || p != p.Masked() {
			return nil, fmt.Errorf("unexpected CN prefix at line %d", len(result)+1)
		}
		result = append(result, text)
	}
	return result, sc.Err()
}

func write(path string, data []byte, verify bool) error {
	if verify {
		previous, err := os.ReadFile(path)
		if err != nil || !bytes.Equal(previous, data) {
			return fmt.Errorf("pinned MRS differs from reviewed source: %s", path)
		}
		return nil
	}
	return os.WriteFile(path, data, 0o644)
}

func run(args []string) error {
	if len(args) != 2 || (args[1] != "--verify" && args[1] != "--generate") {
		return fmt.Errorf("usage: buildmrs CEXING_ROOT --verify|--generate")
	}
	root := args[0]
	input := filepath.Join(root, "third_party/geodata-candidate/inputs")
	v4, err := cidrs(filepath.Join(input, "cn4.txt.gz"), true)
	if err != nil {
		return err
	}
	v6, err := cidrs(filepath.Join(input, "cn6.txt.gz"), false)
	if err != nil {
		return err
	}
	out := filepath.Join(root, "core/rulecatalog/data/mrs")
	verify := args[1] == "--verify"
	if !verify {
		if err := os.MkdirAll(out, 0o755); err != nil {
			return err
		}
	}
	meta := make(map[string]rulecatalog.Artifact)
	for _, def := range rulecatalog.Definitions(append(v4, v6...)) {
		var buf bytes.Buffer
		if err := RP.ConvertToMrs([]byte(strings.Join(def.Lines, "\n")+"\n"), def.Behavior, P.TextRule, &buf); err != nil {
			return err
		}
		digest := sha256.Sum256(buf.Bytes())
		meta[def.Name] = rulecatalog.Artifact{
			SHA256: hex.EncodeToString(digest[:]), Behavior: def.Behavior.String(),
			Bytes: buf.Len(), Classical: def.Classical,
		}
		if err := write(filepath.Join(out, def.Name+".mrs"), buf.Bytes(), verify); err != nil {
			return err
		}
	}
	data, err := json.MarshalIndent(meta, "", "  ")
	if err != nil {
		return err
	}
	return write(filepath.Join(out, "manifest.json"), append(data, '\n'), verify)
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
