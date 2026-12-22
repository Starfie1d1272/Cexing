package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
)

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

// Redaction is independent from logging destinations and diagnostic exports.
// It keeps a process-lifetime union of private config values, bounded so a
// rejected candidate or late event can never flush a live credential.
type logRedactor struct {
	privacyMu      sync.RWMutex
	privateValues  *strings.Replacer
	privateSet     map[string]string
	privateBytes   int
	privacyLimited bool
	key            []byte
}

func newLogRedactor() *logRedactor {
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		return &logRedactor{}
	}
	return &logRedactor{key: key}
}

var ordinaryRedactor = newLogRedactor()

func (r *logRedactor) ready() bool {
	return r != nil && len(r.key) == 32
}

func (r *logRedactor) object(value string) string {
	if value == "" || !r.ready() {
		return ""
	}
	h := hmac.New(sha256.New, r.key)
	h.Write([]byte(value))
	return "object-" + hex.EncodeToString(h.Sum(nil))[:16]
}

var diagnosticURL = regexp.MustCompile(`(?i)[a-z][a-z0-9+.-]*://[^\s<>"']+`)
var diagnosticCredentials = regexp.MustCompile(`(?i)(authorization|proxy-authorization|password|passwd|token|secret|uuid|credential|api[-_]?key)\s*[:=]\s*[^\s,;]+`)
var diagnosticHost = regexp.MustCompile(`(?i)(?:[a-z0-9_-]+\.)+[a-z][a-z0-9-]*|(?:\d{1,3}\.){3}\d{1,3}|\[[a-f0-9:]+\]`)
var diagnosticPath = regexp.MustCompile(`(?:[A-Za-z]:[\\/]|/)[^\s,;()]+`)
var diagnosticHex = regexp.MustCompile(`(?i)\b[0-9a-f]{32,}\b`)
var diagnosticOpaque = regexp.MustCompile(`object-[0-9a-f]{16}`)
var diagnosticAuthorization = regexp.MustCompile(`(?i)(?:\b(?:proxy-)?authorization["']?\s*[:=]\s*|\b(?:Basic|Bearer|Digest|NTLM|Negotiate)\s+)[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*`)
var diagnosticIPv6 = regexp.MustCompile(`(?i)(?:[0-9a-f]{0,4}:){2,}[0-9a-f:.%a-z0-9_-]*`)
var diagnosticQuoted = regexp.MustCompile(`"[^"\n]*"|'[^'\n]*'`)

func (r *logRedactor) text(input string) string {
	if !r.ready() {
		return "DETAIL_OMITTED_REDACTION_UNAVAILABLE"
	}
	s := r
	// Raw URLs (including userinfo/path/query/fragment) are removed before any
	// truncation. No credential can survive at a clipped boundary. One read
	// transaction covers capacity, dictionary and the complete transformation.
	s.privacyMu.RLock()
	defer s.privacyMu.RUnlock()
	if s.privacyLimited {
		return "DETAIL_OMITTED_REDACTION_CAPACITY"
	}
	input = redactControllerSecret(input)
	input = diagnosticAuthorization.ReplaceAllString(input, "authentication=[redacted]")
	protected := map[string]bool{}
	input = diagnosticURL.ReplaceAllStringFunc(input, func(v string) string {
		id := s.object(v)
		protected[id] = true
		return "url-" + id
	})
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
	input = diagnosticQuoted.ReplaceAllStringFunc(input, func(v string) string { return s.object(strings.Trim(v, "\"'")) })
	if len(input) > 2048 {
		input = string([]rune(input)[:min(len([]rune(input)), 512)]) + " [message-truncated]"
	}
	return input
}

func (r *logRedactor) failure(err error, depth int) *diagnosticError {
	if err == nil {
		return nil
	}
	out := &diagnosticError{Kind: fmt.Sprintf("%T", err), Message: r.text(err.Error())}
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
				out.Causes = append(out.Causes, *r.failure(cause, depth+1))
			}
		}
	}
	return out
}

var diagnosticNumberCode = regexp.MustCompile(`^-?[0-9]{1,10}$`)

func diagnosticCodeValue(value string) (string, bool) {
	if diagnosticNumberCode.MatchString(value) {
		n, err := strconv.ParseInt(value, 10, 64)
		if err == nil && n >= -2147483648 && n <= 4294967295 {
			return strconv.FormatInt(n, 10), true
		}
	}
	if strings.HasPrefix(value, "errno:") {
		n, err := strconv.ParseUint(strings.TrimPrefix(value, "errno:"), 10, 64)
		if err == nil && n <= 2147483647 {
			return "errno:" + strconv.FormatUint(n, 10), true
		}
	}
	if strings.HasPrefix(value, "DNS_RCODE_") {
		n, err := strconv.ParseUint(strings.TrimPrefix(value, "DNS_RCODE_"), 10, 16)
		if err == nil && n <= 23 {
			return "DNS_RCODE_" + strconv.FormatUint(n, 10), true
		}
	}
	switch value {
	case "DNS_RESOLVER_UNAVAILABLE", "DNS_EMPTY_RESPONSE", "DNS_NO_ANSWER", "deadline_exceeded", "cancelled":
		return value, true
	}
	return "unknown", false
}

func (r *logRedactor) registerPrivateConfig(input map[string]any) {
	if !r.ready() {
		return
	}
	values := map[string]string{}
	var walk func(any, bool, string)
	walk = func(value any, sensitive bool, key string) {
		switch v := value.(type) {
		case map[string]any:
			for k, item := range v {
				lower := strings.ToLower(k)
				if sensitive || key == "proxy-providers" || key == "rule-providers" || key == "nameserver-policy" || key == "hosts" || key == "assignments" {
					if values[k] != "[redacted]" {
						values[k] = r.object(k)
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
					values[v] = r.object(v)
				}
			}
		}
	}
	walk(input, false, "")
	r.privacyMu.Lock()
	defer r.privacyMu.Unlock()
	if r.privateSet == nil {
		r.privateSet = map[string]string{}
	}
	for key, value := range values {
		if old, ok := r.privateSet[key]; ok {
			if old != "[redacted]" && value == "[redacted]" {
				r.privateSet[key] = value
			}
			continue
		}
		if len(r.privateSet) >= 16384 || r.privateBytes+len(key)+len(value) > 8*1024*1024 {
			r.privacyLimited = true
			continue
		}
		r.privateSet[key] = value
		r.privateBytes += len(key) + len(value)
	}
	keys := []string{}
	for key := range r.privateSet {
		keys = append(keys, key)
	}
	sort.Slice(keys, func(i, j int) bool { return len(keys[i]) > len(keys[j]) })
	pairs := []string{}
	for _, key := range keys {
		pairs = append(pairs, key, r.privateSet[key])
	}
	r.privateValues = strings.NewReplacer(pairs...)
}

func diagnosticPublicConfigValue(key, value string) bool {
	vocabulary := ""
	switch strings.ToLower(key) {
	case "type":
		vocabulary = "direct reject reject-drop compatible pass pass-rule rematch dns ss ssr snell socks5 http vmess vless trojan hysteria hysteria2 wireguard tuic ssh mieru anytls sudoku masque trusttunnel shadowquic openvpn tailscale zerotier selector select url-test fallback load-balance smart relay"
	case "mode":
		vocabulary = "rule global direct region all"
	case "enhanced-mode":
		vocabulary = "fake-ip redir-host"
	case "log-level", "loglevel":
		vocabulary = "debug info warning error silent"
	}
	if vocabulary == "" {
		return false
	}
	for _, allowed := range strings.Fields(vocabulary) {
		if value == allowed {
			return true
		}
	}
	return false
}

func registerPrivateConfig(input map[string]any) {
	ordinaryRedactor.registerPrivateConfig(input)
}

func redactOrdinaryLog(input string) string {
	return ordinaryRedactor.text(input)
}
