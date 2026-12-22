package main

// Evidence is separate from mihomo.log: no successful traffic/request payloads.
// Each process owns one lane; immutable previous-session files survive restart.
import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const diagnosticJournalLimit = 192 * 1024
const diagnosticEventLimit = 256

type diagnosticError struct {
	Kind            string            `json:"kind"`
	Code            string            `json:"code,omitempty"`
	CodeIdentity    string            `json:"codeIdentity,omitempty"`
	Condition       string            `json:"condition,omitempty"`
	DetailOmitted   bool              `json:"detailOmitted,omitempty"`
	Message         string            `json:"message"`
	Causes          []diagnosticError `json:"causes,omitempty"`
	CausesTruncated bool              `json:"causesTruncated,omitempty"`
}
type diagnosticEvent struct {
	Sequence   uint64           `json:"sequence"`
	At         string           `json:"at"`
	Operation  string           `json:"operation"`
	Stage      string           `json:"stage"`
	Outcome    string           `json:"outcome"`
	Object     string           `json:"object,omitempty"`
	DurationMS int64            `json:"durationMs,omitempty"`
	Reason     string           `json:"reason,omitempty"`
	Error      *diagnosticError `json:"error,omitempty"`
	Details    map[string]any   `json:"details,omitempty"`
}
type diagnosticJournal struct {
	Schema        int               `json:"schema"`
	Session       string            `json:"session"`
	StartedAt     string            `json:"startedAt"`
	UpdatedAt     string            `json:"updatedAt"`
	Lane          string            `json:"lane"`
	Dropped       uint64            `json:"dropped"`
	WriteFailures uint64            `json:"writeFailures"`
	LogSuppressed uint64            `json:"logSuppressed"`
	Events        []diagnosticEvent `json:"events"`
}
type diagnosticStore struct {
	mu             sync.Mutex
	privacyMu      sync.RWMutex
	privateValues  *strings.Replacer
	privateSet     map[string]string
	privateBytes   int
	privacyLimited bool
	logWindow      time.Time
	logCount       int
	root           string
	lane           string
	key            []byte
	journal        diagnosticJournal
}

var diagnosticKernelHome atomic.Value
var diagnosticStoresMu sync.Mutex
var diagnosticStores = map[string]*diagnosticStore{}

// Never overwrite a previous journal before the old current has been safely
// moved. Rotation at boot retains last boot plus a tail of the one before it.
func newDiagnosticStore(home, lane string) (*diagnosticStore, error) {
	root := filepath.Join(home, "diagnostics")
	if err := os.MkdirAll(root, 0700); err != nil {
		return nil, err
	}
	st, err := os.Lstat(root)
	if err != nil || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
		return nil, errors.New("DIAGNOSTICS_DIRECTORY_INVALID")
	}
	keyPath := filepath.Join(root, "correlation-key")
	key, err := os.ReadFile(keyPath)
	if os.IsNotExist(err) {
		generated := make([]byte, 32)
		if _, err = rand.Read(generated); err != nil {
			return nil, err
		}
		f, e := os.OpenFile(keyPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if e == nil {
			_, e = f.Write(generated)
			if e == nil {
				e = f.Sync()
			}
			closeErr := f.Close()
			if e == nil {
				e = closeErr
			}
			if e != nil {
				return nil, e
			}
		} else if !os.IsExist(e) {
			return nil, e
		}
		// Another lane can win creation. A short/incomplete key fails closed.
		key, err = os.ReadFile(keyPath)
	}
	if err != nil || len(key) != 32 {
		return nil, errors.New("DIAGNOSTICS_KEY_UNAVAILABLE")
	}
	current := filepath.Join(root, lane+"-current.json")
	previous := filepath.Join(root, lane+"-previous.json")
	older := filepath.Join(root, lane+"-older.json")
	if _, err := os.Stat(current); err == nil {
		if _, err := os.Stat(previous); err == nil {
			if err = os.Rename(previous, older); err != nil {
				return nil, err
			}
		}
		if err = os.Rename(current, previous); err != nil {
			return nil, err
		}
	}
	identity := make([]byte, 16)
	if _, err := rand.Read(identity); err != nil {
		return nil, err
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	s := &diagnosticStore{root: root, lane: lane, key: key, journal: diagnosticJournal{
		Schema: 2, Session: hex.EncodeToString(identity), Lane: lane, StartedAt: now, UpdatedAt: now, Events: []diagnosticEvent{}}}
	if err := s.persist(); err != nil {
		return nil, err
	}
	return s, nil
}
func getDiagnosticStore(home, lane string) (*diagnosticStore, error) {
	if !filepath.IsAbs(home) || (lane != "host" && lane != "kernel") {
		return nil, errors.New("DIAGNOSTICS_INVALID")
	}
	diagnosticStoresMu.Lock()
	defer diagnosticStoresMu.Unlock()
	key := home + "/" + lane
	if s := diagnosticStores[key]; s != nil {
		return s, nil
	}
	s, err := newDiagnosticStore(home, lane)
	if err == nil {
		diagnosticStores[key] = s
	}
	return s, err
}
func (s *diagnosticStore) object(value string) string {
	if value == "" {
		return ""
	}
	h := hmac.New(sha256.New, s.key)
	h.Write([]byte(value))
	return "object-" + hex.EncodeToString(h.Sum(nil))[:16]
}

var diagnosticURL = regexp.MustCompile(`(?i)[a-z][a-z0-9+.-]*://[^\s<>"']+`)
var diagnosticCredentials = regexp.MustCompile(`(?i)(authorization|proxy-authorization|password|passwd|token|secret|uuid|credential|api[-_]?key)\s*[:=]\s*[^\s,;]+`)
var diagnosticHost = regexp.MustCompile(`(?i)(?:[a-z0-9_-]+\.)+[a-z][a-z0-9-]*|(?:\d{1,3}\.){3}\d{1,3}|\[[a-f0-9:]+\]`)
var diagnosticPath = regexp.MustCompile(`(?:[A-Za-z]:[\\/]|/)[^\s,;()]+`)
var diagnosticHex = regexp.MustCompile(`(?i)\b[0-9a-f]{32,}\b`)
var diagnosticOpaque = regexp.MustCompile(`object-[0-9a-f]{16}`)

// Authentication values may contain a scheme, token68 or comma-separated
// parameters (RFC 9110 section 11.6.2). Redact the complete field line and any
// folded continuation, not just its first whitespace-delimited word. For log
// formats without a header name, apply the same rule to known auth schemes.
// Ambiguous same-line suffixes are omitted rather than exposing credentials.
var diagnosticAuthorization = regexp.MustCompile(`(?i)(?:\b(?:proxy-)?authorization["']?\s*[:=]\s*|\b(?:Basic|Bearer|Digest|NTLM|Negotiate)\s+)[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*`)
var diagnosticIPv6 = regexp.MustCompile(`(?i)(?:[0-9a-f]{0,4}:){2,}[0-9a-f:.%a-z0-9_-]*`)

func (s *diagnosticStore) text(input string) string {
	// Raw URLs (including userinfo/path/query/fragment) are removed before any
	// truncation. No credential can survive at a clipped boundary.
	// One read transaction covers capacity, dictionary and the complete text
	// transformation. A registration cannot publish a skipped value between them.
	s.privacyMu.RLock()
	defer s.privacyMu.RUnlock()
	if s.privacyLimited {
		return "DETAIL_OMITTED_REDACTION_CAPACITY"
	}
	input = redactControllerSecret(input)
	input = diagnosticAuthorization.ReplaceAllString(input, "authentication=[redacted]")
	protected := map[string]bool{}
	input = diagnosticURL.ReplaceAllStringFunc(input, func(v string) string { id := s.object(v); protected[id] = true; return "url-" + id })
	input = diagnosticCredentials.ReplaceAllString(input, "credential=[redacted]")
	input = diagnosticIPv6.ReplaceAllStringFunc(input, func(value string) string {
		if address, err := netip.ParseAddr(value); err == nil && address.Is6() {
			return s.object(value)
		}
		return value
	})
	if s.privateValues != nil {
		// Do not let a short credential or node label rewrite generated opaque
		// IDs or URL delimiters before the whole URL has been removed.
		parts := diagnosticOpaque.FindAllStringIndex(input, -1)
		last := 0
		var safe strings.Builder
		for _, part := range parts {
			safe.WriteString(s.privateValues.Replace(input[last:part[0]]))
			opaque := input[part[0]:part[1]]
			if protected[opaque] {
				safe.WriteString(opaque)
			} else {
				safe.WriteString(s.privateValues.Replace(opaque))
			}
			last = part[1]
		}
		safe.WriteString(s.privateValues.Replace(input[last:]))
		input = safe.String()
	}
	input = diagnosticHex.ReplaceAllString(input, "[redacted-id]")
	input = diagnosticHost.ReplaceAllStringFunc(input, s.object)
	input = diagnosticPath.ReplaceAllStringFunc(input, func(v string) string { return "path-" + s.object(v) })
	// Arbitrary quoted node labels and user-controlled config fragments are private.
	input = regexp.MustCompile(`"[^"\n]*"|'[^'\n]*'`).ReplaceAllStringFunc(input, func(v string) string { return s.object(strings.Trim(v, "\"'")) })
	if len(input) > 2048 {
		input = string([]rune(input)[:min(len([]rune(input)), 512)]) + " [message-truncated]"
	}
	return input
}
func (s *diagnosticStore) failure(err error, depth int) *diagnosticError {
	if err == nil {
		return nil
	}
	out := &diagnosticError{Kind: fmt.Sprintf("%T", err), Message: s.text(err.Error())}
	out.DetailOmitted = out.Message == "DETAIL_OMITTED_REDACTION_CAPACITY"
	if code, known := diagnosticCodeValue(err.Error()); known {
		out.Code = code
	}
	var errno syscall.Errno
	if errors.As(err, &errno) {
		out.Code = fmt.Sprintf("errno:%d", int(errno))
	}
	if errors.Is(err, context.Canceled) {
		out.Code = "cancelled"
	}
	if errors.Is(err, os.ErrDeadlineExceeded) || errors.Is(err, context.DeadlineExceeded) {
		out.Code = "deadline_exceeded"
	}
	causes := []error{}
	if joined, ok := err.(interface{ Unwrap() []error }); ok {
		causes = joined.Unwrap()
	} else if cause := errors.Unwrap(err); cause != nil {
		causes = []error{cause}
	}
	out.CausesTruncated = len(causes) > 4 || (depth >= 4 && len(causes) > 0)
	if depth < 4 {
		for _, cause := range causes[:min(len(causes), 4)] {
			if cause != nil {
				out.Causes = append(out.Causes, *s.failure(cause, depth+1))
			}
		}
	}
	return out
}

func (s *diagnosticStore) record(e diagnosticEvent) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	e.Sequence = 1
	if n := len(s.journal.Events); n > 0 {
		e.Sequence = s.journal.Events[n-1].Sequence + 1
	}
	e.At = time.Now().UTC().Format(time.RFC3339Nano)
	if e.Details == nil {
		e.Details = map[string]any{}
	}
	labels := map[string]string{}
	for key, value := range map[string]string{"operation": e.Operation, "stage": e.Stage, "outcome": e.Outcome, "reason": e.Reason} {
		if key == "reason" && value == "" {
			continue
		}
		vocabulary := diagnosticOperations
		switch key {
		case "stage":
			vocabulary = diagnosticStages
		case "outcome":
			vocabulary = diagnosticOutcomes
		case "reason":
			vocabulary = diagnosticReasons
		}
		labels[key] = diagnosticEnum(value, vocabulary)
		if labels[key] == "unknown" && value != "" && value != "unknown" {
			e.Details[key+"Identity"] = s.object(value)
		}
	}
	e.Operation = labels["operation"]
	e.Stage = labels["stage"]
	e.Outcome = labels["outcome"]
	e.Reason = labels["reason"]
	e.Object = s.object(e.Object)
	s.journal.UpdatedAt = e.At
	s.journal.Events = append(s.journal.Events, e)
	for {
		data, _ := json.Marshal(s.journal)
		if len(data) <= diagnosticJournalLimit && len(s.journal.Events) <= diagnosticEventLimit {
			break
		}
		s.journal.Events = s.journal.Events[1:]
		s.journal.Dropped++
	}
	if err := s.persist(); err != nil {
		s.journal.WriteFailures++
		return err
	}
	return nil
}
func (s *diagnosticStore) persist() error {
	data, err := json.Marshal(s.journal)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(s.root, "."+s.lane+"-pending-")
	if err != nil {
		return err
	}
	temp := f.Name()
	defer os.Remove(temp)
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err = os.Rename(temp, filepath.Join(s.root, s.lane+"-current.json")); err != nil {
		return err
	}
	dir, err := os.Open(s.root)
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}
func kernelDiagnostic(stage, outcome string, err error, details map[string]any) {
	s, e := getDiagnosticStore(diagnosticKernelDirectory(), "kernel")
	if e != nil {
		return
	}
	_ = s.record(diagnosticEvent{Operation: "vpn", Stage: stage, Outcome: outcome, Error: s.failure(err, 0), Details: details})
}

// Persist operational and failed dial/DNS logs only. Successful traffic and
// general upstream logs never enter the support evidence stream.
func kernelDiagnosticLog(level, payload string) {
	eligible := strings.HasPrefix(payload, "[OHOS]") || strings.HasPrefix(payload, "[TCP] dial ") || strings.HasPrefix(payload, "[UDP] dial ") || strings.HasPrefix(payload, "[UDP] Resolve Ip error:") || strings.HasPrefix(payload, "Start DNS server") || strings.HasPrefix(payload, "[DNS]")
	if !eligible || (level != "warning" && level != "error") {
		return
	}
	s, err := getDiagnosticStore(diagnosticKernelDirectory(), "kernel")
	if err != nil {
		return
	}
	s.mu.Lock()
	now := time.Now()
	if now.Sub(s.logWindow) >= time.Second {
		s.logWindow = now
		s.logCount = 0
	}
	if s.logCount >= 8 {
		s.journal.LogSuppressed++
		s.mu.Unlock()
		return
	}
	s.logCount++
	s.mu.Unlock()
	_ = s.record(diagnosticEvent{Operation: "core", Stage: "runtime_error", Outcome: level, Error: s.logFailure(payload)})
}

// Values from the runtime input are used in memory only to redact bare node
// labels and credentials in upstream causes. Keep a process-lifetime union:
// rejected candidates and late events from earlier configs remain private.
// At its explicit bound, omit free text rather than evicting a live secret.
// Never persist this mapping.
func (s *diagnosticStore) registerPrivateConfig(input map[string]any) {
	values := map[string]string{}
	var walk func(any, bool, string)
	walk = func(value any, sensitive bool, key string) {
		switch v := value.(type) {
		case map[string]any:
			for k, item := range v {
				lower := strings.ToLower(k)
				if sensitive || key == "proxy-providers" || key == "rule-providers" || key == "nameserver-policy" || key == "hosts" || key == "assignments" {
					if values[k] != "[redacted]" {
						values[k] = s.object(k)
					}
				}
				private := sensitive || strings.Contains(lower, "password") || strings.Contains(lower, "secret") || strings.Contains(lower, "token") || strings.Contains(lower, "uuid") || strings.Contains(lower, "auth") || strings.Contains(lower, "key") || strings.Contains(lower, "headers") || lower == "username" || lower == "private-key"
				walk(item, private, lower)
			}
		case []any:
			for _, item := range v {
				walk(item, sensitive, key)
			}
		case int, int64, uint64, float64, bool:
			if sensitive {
				values[fmt.Sprint(v)] = "[redacted]"
			}
		case string:
			if len(v) == 0 {
				return
			}
			if sensitive {
				values[v] = "[redacted]"
			} else if !diagnosticPublicConfigValue(key, v) {
				if values[v] != "[redacted]" {
					values[v] = s.object(v)
				}
			}
		}
	}
	walk(input, false, "")
	s.privacyMu.Lock()
	defer s.privacyMu.Unlock()
	if s.privateSet == nil {
		s.privateSet = map[string]string{}
	}
	for key, value := range values {
		if old, ok := s.privateSet[key]; ok {
			if old != "[redacted]" && value == "[redacted]" {
				s.privateSet[key] = value
			}
			continue
		}
		if len(s.privateSet) >= 16384 || s.privateBytes+len(key)+len(value) > 8*1024*1024 {
			s.privacyLimited = true
			continue
		}
		s.privateSet[key] = value
		s.privateBytes += len(key) + len(value)
	}
	keys := []string{}
	for key := range s.privateSet {
		keys = append(keys, key)
	}
	sort.Slice(keys, func(i, j int) bool { return len(keys[i]) > len(keys[j]) })
	pairs := []string{}
	for _, key := range keys {
		pairs = append(pairs, key, s.privateSet[key])
	}
	s.privateValues = strings.NewReplacer(pairs...)
}

func diagnosticKernelDirectory() string { home, _ := diagnosticKernelHome.Load().(string); return home }
