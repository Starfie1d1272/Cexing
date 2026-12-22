package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/chi"
	MHTTP "github.com/metacubex/http"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/hub/route"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
	logrus "github.com/sirupsen/logrus"
	"gopkg.in/yaml.v3"
)

const controllerSecretFile = "controller-security/secret"
const maxConfigBytes = 16 * 1024 * 1024

// Transport counts JSON escapes/wrapping separately; decoded YAML remains 16 MiB.
const maxConfigRequestBytes = maxConfigBytes*6 + 64*1024

var (
	controllerSecret    string
	secretMu            sync.RWMutex
	sessionMu           sync.RWMutex
	controllerSession   string // readiness token, never a credential
	sessionActive       bool
	configDigest        string
	configRevision      uint64
	trafficBaselineUp   int64
	trafficBaselineDown int64
	activeOverrides     string // accessed under runLock
	controllerUIError   string // copied into immutable route handlers on startup
	lastMemoryFreeUnix  atomic.Int64
)

type controllerSessionInfo struct {
	Active         bool   `json:"active"`
	Session        string `json:"session,omitempty"`
	ConfigDigest   string `json:"configDigest,omitempty"`
	ConfigRevision uint64 `json:"configRevision"`
}

func setControllerSession(token string) {
	sessionMu.Lock()
	controllerSession = token
	sessionActive = false
	configDigest = ""
	configRevision = 0
	trafficBaselineUp = 0
	trafficBaselineDown = 0
	sessionMu.Unlock()
}

func activateControllerSession(digest string) {
	up, down := statistic.DefaultManager.Total()
	sessionMu.Lock()
	if controllerSession != "" {
		sessionActive = true
		configDigest = digest
		configRevision = 0
		trafficBaselineUp = up
		trafficBaselineDown = down
	}
	sessionMu.Unlock()
}

func commitControllerRevision(digest string) {
	sessionMu.Lock()
	if controllerSession != "" && sessionActive {
		configDigest = digest
		configRevision++
	}
	sessionMu.Unlock()
}

func invalidateControllerSession() {
	sessionMu.Lock()
	controllerSession = ""
	sessionActive = false
	configDigest = ""
	configRevision = 0
	trafficBaselineUp = 0
	trafficBaselineDown = 0
	sessionMu.Unlock()
}

func controllerSessionState() controllerSessionInfo {
	sessionMu.RLock()
	defer sessionMu.RUnlock()
	if !sessionActive || controllerSession == "" {
		return controllerSessionInfo{Active: false}
	}
	return controllerSessionInfo{
		Active:         true,
		Session:        controllerSession,
		ConfigDigest:   configDigest,
		ConfigRevision: configRevision,
	}
}

type trafficTotalSnapshot struct {
	Session       string `json:"session"`
	UploadTotal   int64  `json:"uploadTotal"`
	DownloadTotal int64  `json:"downloadTotal"`
}

func currentTrafficTotal() trafficTotalSnapshot {
	sessionMu.RLock()
	defer sessionMu.RUnlock()
	if !sessionActive || controllerSession == "" {
		return trafficTotalSnapshot{}
	}
	up, down := statistic.DefaultManager.Total()
	up -= trafficBaselineUp
	down -= trafficBaselineDown
	if up < 0 {
		up = 0
	}
	if down < 0 {
		down = 0
	}
	return trafficTotalSnapshot{
		Session:       controllerSession,
		UploadTotal:   up,
		DownloadTotal: down,
	}
}

func configIdentity(text, overrides string) string {
	sum := sha256.Sum256([]byte(text + "\n--cexing-overrides--\n" + overrides))
	return hex.EncodeToString(sum[:])
}

func init() {
	// Register runs inside Mihomo's authenticated group. Exact routes replace
	// embedded PUT/PATCH handlers without modifying dependency source.
	route.Register(func(r chi.Router) {
		r.Get("/logs", getControllerLogs)
		r.Post("/ohos/diagnostics/check", getDiagnosticCheck)
		uiError := controllerUIError
		r.Get("/ohos/ui-status", func(w MHTTP.ResponseWriter, req *MHTTP.Request) {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(struct {
				Available bool   `json:"available"`
				Error     string `json:"error"`
			}{uiError == "", uiError})
		})
		r.Get("/ohos/session", func(w MHTTP.ResponseWriter, req *MHTTP.Request) {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(controllerSessionState())
		})
		r.Get("/ohos/managed-status", getManagedStatusHandler)
		r.Get("/ohos/traffic-total", getTrafficTotalHandler)
		r.Post("/ohos/memory/free", freeMemoryHandler)
		for _, path := range []string{"/configs", "/configs/"} {
			r.Put(path, reloadPlatformConfig)
			r.Patch(path, patchPlatformConfig)
		}
		// Host exec/core replacement and UI downloads belong to app lifecycle.
		for _, path := range []string{"/restart", "/restart/", "/restart/*", "/upgrade", "/upgrade/", "/upgrade/*"} {
			r.HandleFunc(path, func(w MHTTP.ResponseWriter, req *MHTTP.Request) {
				controllerError(w, 405, "operation belongs to the VPN host")
			})
		}
	})
}

// Go is the sole writer; app processes read the same private 0700/0600 file.
// This protects against other app UIDs, not a compromised process of this app.
// Profiles, Settings, IPC Wants and saved YAML never carry this credential.
func initControllerSecurity(home string) error {
	dir := filepath.Join(home, "controller-security")
	if err := os.Mkdir(dir, 0o700); err != nil && !os.IsExist(err) {
		return errors.New("controller: cannot create private credential directory")
	}
	st, err := os.Lstat(dir)
	if err != nil || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
		return errors.New("controller: invalid private credential directory")
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return errors.New("controller: cannot protect credential directory")
	}
	path := filepath.Join(home, controllerSecretFile)
	secret := ""
	st, err = os.Lstat(path)
	if os.IsNotExist(err) {
		bytes := make([]byte, 32)
		if _, err := rand.Read(bytes); err != nil {
			return errors.New("controller: secure random unavailable")
		}
		secret = hex.EncodeToString(bytes)
		f, err := os.CreateTemp(dir, ".secret-")
		if err != nil {
			return errors.New("controller: cannot persist credential")
		}
		temp := f.Name()
		defer os.Remove(temp)
		_, writeErr := f.WriteString(secret)
		syncErr := f.Sync()
		closeErr := f.Close()
		if writeErr != nil || syncErr != nil || closeErr != nil {
			return errors.New("controller: cannot persist credential")
		}
		if err := os.Rename(temp, path); err != nil {
			return errors.New("controller: cannot persist credential")
		}
	} else {
		if err != nil || !st.Mode().IsRegular() || st.Mode().Perm()&0o077 != 0 || st.Size() != 64 {
			return errors.New("controller: invalid private credential file")
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return errors.New("controller: cannot read credential")
		}
		secret = string(data)
	}
	decoded, err := hex.DecodeString(secret)
	if err != nil || len(decoded) != 32 || hex.EncodeToString(decoded) != secret {
		return errors.New("controller: invalid credential; refusing unauthenticated startup")
	}
	secretMu.Lock()
	controllerSecret = secret
	secretMu.Unlock()
	logrus.SetOutput(controllerLogWriter{})
	return nil
}

func redactControllerSecret(text string) string {
	secretMu.RLock()
	defer secretMu.RUnlock()
	if controllerSecret != "" {
		return strings.ReplaceAll(text, controllerSecret, "[REDACTED]")
	}
	return text
}

type controllerLogWriter struct{}

func (controllerLogWriter) Write(p []byte) (int, error) {
	_, err := io.WriteString(os.Stdout, redactOrdinaryLog(string(p)))
	return len(p), err
}

// One platform projection for managed snapshots and runtime config alike.
// Display snapshots must never contain either subscription or app secret.
func projectPlatformConfig(overlay map[string]any) {
	applyPlatformDefaults(overlay)
	// Subscription bind-address cannot defeat a confirmed host LAN toggle.
	if allowed, _ := overlay["allow-lan"].(bool); allowed {
		overlay["bind-address"] = "*"
	} else {
		overlay["bind-address"] = "127.0.0.1"
	}
	// Host LAN consent shares only the host's mixed proxy. Generic inbounds
	// have independent addresses and do not consult Mihomo's AllowLan flag.
	for _, key := range []string{"port", "socks-port", "redir-port", "tproxy-port"} {
		overlay[key] = 0
	}
	overlay["ss-config"] = ""
	overlay["vmess-config"] = ""
	overlay["tuic-server"] = map[string]any{"enable": false}
	overlay["tunnels"] = []any{}
	if listeners, ok := overlay["listeners"].([]any); ok {
		for _, item := range listeners {
			if inbound, ok := item.(map[string]any); ok {
				// The upstream inbound decoder is case insensitive.
				for key := range inbound {
					if strings.EqualFold(key, "listen") {
						delete(inbound, key)
					}
				}
				inbound["listen"] = "127.0.0.1"
			}
		}
	}
	// The TUN resolver is in-process. Standalone DNS must never be exposed by a
	// subscription or managed render; LAN proxy consent does not authorize LAN DNS.
	if dns, ok := overlay["dns"].(map[string]any); ok && dns != nil {
		dns["listen"] = defaultDNSListen
	}
	delete(overlay, "secret")
	overlay["external-controller"] = defaultController
	for _, key := range []string{"external-controller-tls", "external-controller-unix", "external-controller-pipe", "external-doh-server", "external-ui-url", "external-ui-name"} {
		overlay[key] = ""
	}
	overlay["external-controller-routing-mark"] = 0
	overlay["external-controller-cors"] = map[string]any{"allow-origins": []string{"http://" + defaultController}, "allow-private-network": false}
	overlay["external-ui"] = "ui"
	overlay["tun"] = map[string]any{"enable": false}
	overlay["iptables"] = map[string]any{"enable": false}
	if ntp, ok := overlay["ntp"].(map[string]any); ok {
		ntp["write-to-system"] = false
	}
}

// Sensitive final injection is exclusively in-memory, after projection.
// Never persist or expose this map.
func enforcePlatformSecurity(overlay map[string]any) {
	projectPlatformConfig(overlay)
	overlay["secret"] = controllerSecret
}

// CMFA skips upstream safe-path checks. Validate both provider vehicles before
// parsing: HTTP vehicles write their cache paths, and file vehicles read them.
// App-owned credentials must never be used as either kind of provider resource.
func validateProviderPaths(raw *config.RawConfig) error {
	for prefix, providers := range map[string]map[string]map[string]any{"proxies": raw.ProxyProvider, "rules": raw.RuleProvider} {
		for _, provider := range providers {
			kind, err := providerStringField(provider, "type")
			if err != nil {
				return err
			}
			path, err := providerStringField(provider, "path")
			if err != nil {
				return err
			}
			url, err := providerStringField(provider, "url")
			if err != nil {
				return err
			}
			if kind != "http" && kind != "file" {
				continue // malformed and inline vehicles remain upstream's responsibility
			}
			if path == "" && kind == "http" {
				path = constant.Path.GetPathByHash(prefix, url)
			}
			if err := validateProviderPath(path); err != nil {
				return err
			}
		}
	}
	return nil
}

// The upstream structure decoder matches keys case-insensitively. Match that
// lookup while rejecting ambiguous aliases instead of trusting map iteration.
func providerStringField(provider map[string]any, field string) (string, error) {
	value := ""
	found := false
	for key, candidate := range provider {
		if !strings.EqualFold(key, field) {
			continue
		}
		if found {
			return "", errors.New("provider contains ambiguous field aliases")
		}
		var ok bool
		value, ok = candidate.(string)
		if !ok {
			return "", errors.New("provider type, path and URL must be strings")
		}
		found = true
	}
	return value, nil
}

func validateProviderPath(path string) error {
	unsafe := errors.New("provider path is outside allowed app resource files")
	resolved := filepath.Clean(constant.Path.Resolve(path))
	rel, err := filepath.Rel(homeDir, resolved)
	if err != nil || !filepath.IsLocal(rel) || rel == "." {
		return unsafe
	}
	parts := strings.Split(rel, string(filepath.Separator))
	// Managed offline .mrs rules live under managed-rules/ and are explicitly allowed.
	// Private profile stores, credentials, diagnostics and UI roots remain isolated.
	if parts[0] == "backups" || parts[0] == "profiles" || parts[0] == "profiles-v2" || parts[0] == "profile-versions" || parts[0] == "controller-security" || parts[0] == "diagnostics" || parts[0] == "ui" ||
		strings.HasPrefix(parts[0], "zashboard-staging-") || strings.HasPrefix(parts[0], "zashboard-quarantine-") {
		return unsafe
	}
	// Upstream treats reserved filenames case-insensitively; geodata and diagnostic
	// files are owned by the host rather than by provider caches.
	reservedFiles := []string{"Model.bin", "geoip.metadb", "GeoIP.dat", "GeoSite.dat", "ASN.mmdb", "Country.mmdb", "geoip.db", "mihomo.log", "mihomo.log.old", "last_start_error.txt"}
	for _, name := range reservedFiles {
		if strings.EqualFold(parts[0], name) {
			return unsafe
		}
	}
	secret, err := os.Lstat(filepath.Join(homeDir, controllerSecretFile))
	if err != nil {
		return unsafe
	}
	protected := []os.FileInfo{secret}
	entries, err := os.ReadDir(homeDir)
	if err != nil {
		return unsafe
	}
	for _, entry := range entries {
		for _, name := range reservedFiles {
			if strings.EqualFold(entry.Name(), name) {
				info, err := os.Lstat(filepath.Join(homeDir, entry.Name()))
				if err != nil {
					return unsafe
				}
				protected = append(protected, info)
				break
			}
		}
	}
	current := homeDir
	for _, part := range parts {
		current = filepath.Join(current, part)
		info, err := os.Lstat(current)
		if os.IsNotExist(err) {
			continue // normal HTTP cache directories need not exist yet
		}
		if err != nil || info.Mode()&os.ModeSymlink != 0 || os.SameFile(info, secret) {
			return unsafe
		}
		for _, reserved := range protected {
			if os.SameFile(info, reserved) {
				return unsafe
			}
		}
	}
	return nil
}

func preparePlatformConfigWithStatus(text, overrides string) (*config.Config, ManagedStatus, error) {
	if controllerSecret == "" {
		return nil, ManagedStatus{}, errors.New("controller: credential unavailable")
	}
	if len(text) > maxConfigBytes {
		return nil, ManagedStatus{}, errors.New("configuration exceeds size limit")
	}
	overlay := map[string]any{}
	if err := yaml.Unmarshal([]byte(text), &overlay); err != nil || overlay == nil {
		return nil, ManagedStatus{}, errors.New("mihomoStartTun: parse configJson failed")
	}
	// Generic listeners can also create TUN devices; disabling only raw.tun
	// is insufficient. Reject this alternate path instead of silently dropping it.
	if listeners, ok := overlay["listeners"].([]any); ok {
		for _, item := range listeners {
			if listener, ok := item.(map[string]any); ok {
				if kind, ok := listener["type"].(string); ok && strings.EqualFold(kind, "tun") {
					return nil, ManagedStatus{}, errors.New("platform prohibits additional TUN listeners")
				}
			}
		}
	}
	managedOpts, err := parseManagedOptions(overrides)
	if err != nil {
		return nil, ManagedStatus{}, err
	}
	registerPrivateConfig(overlay)
	if overrideMap := map[string]any{}; yaml.Unmarshal([]byte(overrides), &overrideMap) == nil {
		registerPrivateConfig(overrideMap)
	}
	overlay, dnsPolicyEntries, managedStatus, err := renderSmartConfig(overlay, managedOpts, homeDir)
	if err != nil {
		return nil, ManagedStatus{}, err
	}
	cfg, err := compilePlatformConfig(overlay, dnsPolicyEntries, overrides)
	if err != nil {
		return nil, ManagedStatus{}, err
	}
	managedStatus = finalizeManagedStatus(cfg, managedOpts, managedStatus)
	return cfg, managedStatus, nil // never return arbitrary YAML values / credentials in errors
}

func compilePlatformConfig(overlay map[string]any, dnsPolicyEntries []dnsPolicyEntry, overrides string) (*config.Config, error) {
	applyOverrides(overlay, overrides)
	if level, exists := overlay["log-level"]; !exists || level == nil || level == "" {
		overlay["log-level"] = "warning"
	}
	enforcePlatformSecurity(overlay)
	buf, err := yaml.Marshal(overlay)
	if err != nil {
		return nil, errors.New("configuration cannot be encoded")
	}
	raw := config.DefaultRawConfig()
	if err := yaml.Unmarshal(buf, raw); err != nil {
		return nil, errors.New("configuration has invalid field types")
	}
	if len(dnsPolicyEntries) > 0 {
		raw.DNS.NameServerPolicy = buildOrderedNameServerPolicy(dnsPolicyEntries)
	}
	if err := validateProviderPaths(raw); err != nil {
		return nil, err
	}
	cfg, err := config.ParseRawConfig(raw)
	if err != nil {
		return nil, errors.New("configuration validation failed")
	}
	// Static UI is owned by our explicit router path. With nonempty ExternalUI,
	// Mihomo's executor attempts AutoDownloadUI even when its URL is empty.
	// Disable that updater in the runtime object; never SetUIPath("").
	cfg.Controller.ExternalUI = ""
	return cfg, nil
}

func validateUIRoot() error {
	root := filepath.Join(homeDir, "ui")
	st, err := os.Lstat(root)
	if err != nil || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
		return errors.New("UI root unavailable")
	}
	if err := filepath.WalkDir(root, func(path string, entry os.DirEntry, err error) error {
		if err != nil || entry.Type()&os.ModeSymlink != 0 || (!entry.IsDir() && !entry.Type().IsRegular()) {
			return errors.New("UI contains unsafe files")
		}
		return nil
	}); err != nil {
		return err
	}
	return validateSelectedUI(root)
}

func startController() error {
	uiRoot := filepath.Join(homeDir, "ui")
	controllerUIError = ""
	if err := validateUIRoot(); err != nil {
		// secret is already a validated regular file. A child beneath that file
		// can never be a filesystem root; locked HTTP Dir maps ENOTDIR to 404.
		// Never use SetUIPath(""): Mihomo resolves it to private homeDir.
		uiRoot = filepath.Join(homeDir, controllerSecretFile, "ui-disabled")
		controllerUIError = "面板资源不可用，请重新准备；VPN 可继续运行"
		log.Warnln("[OHOS] UI unavailable; authenticated API and VPN startup continue")
	}
	challenge := make([]byte, 16)
	if _, err := rand.Read(challenge); err != nil {
		return errors.New("controller: secure random unavailable")
	}
	route.SetUIPath(uiRoot)
	// The host owns one synchronous listener and closes HTTP plus hijacked WS.
	if err := serveController(); err != nil {
		return err
	}
	setControllerSession(hex.EncodeToString(challenge))
	return nil
}

func getManagedStatusHandler(w MHTTP.ResponseWriter, req *MHTTP.Request) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(getManagedStatus())
}

func getTrafficTotalHandler(w MHTTP.ResponseWriter, req *MHTTP.Request) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(currentTrafficTotal())
}

func triggerThrottledFreeMemory() {
	now := time.Now().Unix()
	last := lastMemoryFreeUnix.Load()
	if now-last >= 10 && lastMemoryFreeUnix.CompareAndSwap(last, now) {
		debug.FreeOSMemory()
	}
}

func freeMemoryHandler(w MHTTP.ResponseWriter, req *MHTTP.Request) {
	triggerThrottledFreeMemory()
	w.WriteHeader(MHTTP.StatusNoContent)
}

func controllerError(w MHTTP.ResponseWriter, code int, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]string{"message": message})
}

func reloadPlatformConfig(w MHTTP.ResponseWriter, req *MHTTP.Request) {
	epoch := controllerEpoch.Load()
	var body struct {
		ExpectedSession  string  `json:"expectedSession"`
		ExpectedRevision *uint64 `json:"expectedRevision"`
		Payload          string  `json:"payload"`
		Overrides        *string `json:"overrides"`
	}
	decoder := json.NewDecoder(io.LimitReader(req.Body, maxConfigRequestBytes+1))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&body) != nil || decoder.Decode(new(any)) != io.EOF || body.Payload == "" || body.ExpectedSession == "" || body.ExpectedRevision == nil {
		controllerError(w, 400, "provide configuration payload, expectedSession and expectedRevision")
		return
	}
	if req.URL.RawQuery != "" {
		controllerError(w, 400, "configuration query parameters are not supported")
		return
	}
	text := body.Payload
	runLock.Lock()
	defer runLock.Unlock()
	state := controllerSessionState()
	if !initialized || !controllerRunning.Load() || epoch != controllerEpoch.Load() || !state.Active || body.ExpectedSession != state.Session {
		controllerError(w, 409, "core session is not active")
		return
	}
	if *body.ExpectedRevision != state.ConfigRevision {
		controllerError(w, 409, "stale configuration revision")
		return
	}
	overrides := activeOverrides
	identityOverrides := activeOverrides
	if body.Overrides != nil {
		identityOverrides = *body.Overrides
		// REST authentication permits config reload, not LAN risk consent.
		// Only native startup may supply Settings' confirmed sharing policy.
		current, requested := map[string]any{}, map[string]any{}
		_ = yaml.Unmarshal([]byte(activeOverrides), &current)
		if yaml.Unmarshal([]byte(*body.Overrides), &requested) != nil || requested == nil {
			controllerError(w, 400, "invalid host overrides")
			return
		}
		allowed, _ := current["allowLan"].(bool)
		if value, exists := requested["allowLan"]; exists {
			if enabled, valid := value.(bool); !valid || enabled != allowed {
				controllerError(w, 400, "LAN policy requires host confirmation and VPN restart")
				return
			}
		}
		requested["allowLan"] = allowed
		// The shared port is also owned by native Settings, not the panel.
		port := current["mixedPort"]
		if port == nil {
			port = defaultMixedPort
		}
		if value, exists := requested["mixedPort"]; exists {
			if number, valid := value.(int); !valid || number != port {
				controllerError(w, 400, "proxy port requires host settings and VPN restart")
				return
			}
		}
		requested["mixedPort"] = port
		bytes, err := json.Marshal(requested)
		if err != nil {
			controllerError(w, 400, "invalid host overrides")
			return
		}
		overrides = string(bytes)
	}
	cfg, status, err := preparePlatformConfigWithStatus(text, overrides)
	if err != nil {
		controllerError(w, 400, err.Error())
		return
	}
	// executor does not recreate Controller; system-fd TUN stays host-owned.
	executor.ApplyConfig(cfg, true)
	applyLogOverride(overrides)
	setOrdinaryLogLevel(cfg.General.LogLevel)
	activeOverrides = overrides
	if opts, parseErr := parseManagedOptions(overrides); parseErr == nil {
		status = finalizeManagedStatus(cfg, opts, status)
	}
	setManagedStatus(status)
	commitControllerRevision(configIdentity(text, identityOverrides))
	time.AfterFunc(2*time.Second, triggerThrottledFreeMemory)
	w.WriteHeader(MHTTP.StatusNoContent)
}

func patchPlatformConfig(w MHTTP.ResponseWriter, req *MHTTP.Request) {
	epoch := controllerEpoch.Load()
	values := map[string]string{}
	decoder := json.NewDecoder(io.LimitReader(req.Body, 4096))
	if decoder.Decode(&values) != nil || decoder.Decode(new(any)) != io.EOF || len(values) == 0 {
		controllerError(w, 400, "invalid settings patch")
		return
	}
	for key, value := range values {
		switch key {
		case "mode":
			if _, ok := tunnel.ModeMapping[value]; !ok {
				controllerError(w, 400, "invalid mode")
				return
			}
		case "log-level":
			if _, ok := log.LogLevelMapping[value]; !ok {
				controllerError(w, 400, "invalid log level")
				return
			}
		default:
			controllerError(w, 400, "only mode and log-level may be patched")
			return
		}
	}
	runLock.Lock()
	defer runLock.Unlock()
	if !controllerRunning.Load() || epoch != controllerEpoch.Load() {
		controllerError(w, 409, "core session is not active")
		return
	}
	if value, ok := values["mode"]; ok {
		tunnel.SetMode(tunnel.ModeMapping[value])
	}
	if value, ok := values["log-level"]; ok {
		level := log.LogLevelMapping[value]
		log.SetLevel(level)
		setOrdinaryLogLevel(level)
	}
	w.WriteHeader(MHTTP.StatusNoContent)
}
