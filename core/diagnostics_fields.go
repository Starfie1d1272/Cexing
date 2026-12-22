package main

import (
	"regexp"
	"strconv"
	"strings"
)

// These are vocabularies, not syntax filters. An identifier-shaped credential
// must never become a plaintext diagnostic label or error code.
const diagnosticOperations = "vpn host core profile subscription configuration entry recovery connection fixture check_controller check_dns check_connection check_delay check_bandwidth"
const diagnosticStages = "authorization service vpn protect assets core-init config core-start readiness system_authorization system_stop service_bind service_unbind network_protect resource_prepare core_init effective_config config_parse controller_listen config_apply tun_start core_ready core_stop config_reload_parse config_reload settings_patch runtime_error controller_transport controller_credentials controller_authorization controller_http controller_version precondition dns_exchange proxy_dial tls_handshake http_status state_observation environment test native_evidence recovery_probe recovery_binding recovery_validation runtime_validation start_precondition service_binding kernel_readiness stop tun_create geodata_prepare smart_model_prepare panel_assets_prepare core_initialize configuration_prepare core_start tun_destroy late_tun_destroy"
const diagnosticOutcomes = "started success failed skipped unknown cancelled observed projected completed applied rejected warning error"
const diagnosticReasons = "requires_explicit_bandwidth_test credentials_unavailable core_not_ready proxy_not_selected transport_error not_reported evidence_unavailable extension_event_via_ipc snapshot_missing_at_stop_return retired_request_not_collected native_snapshot_not_collected"
const diagnosticProxyTypes = "direct reject reject-drop compatible pass pass-rule rematch dns ss ssr snell socks5 http vmess vless trojan hysteria hysteria2 wireguard tuic ssh mieru anytls sudoku masque trusttunnel shadowquic openvpn tailscale zerotier selector select url-test fallback load-balance smart relay"

func diagnosticEnum(value, vocabulary string) string {
	for _, allowed := range strings.Fields(vocabulary) {
		if value == allowed {
			return value
		}
	}
	return "unknown"
}
func (s *diagnosticStore) enumField(out map[string]any, key, value, vocabulary string) {
	out[key] = diagnosticEnum(value, vocabulary)
	if out[key] == "unknown" && value != "" && value != "unknown" {
		out[key+"Identity"] = s.object(value)
	}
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
		n, err := strconv.ParseUint(strings.TrimPrefix(value, "errno:"), 10, 32)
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
	const fixed = "GEOSITE_MISSING RESOURCE_MISSING PROVIDER_UNRESOLVED VALIDATOR_BUSY VALIDATOR_HOME CONFIG_INVALID CORE_VALIDATION_FAILED VERSION_INVALID VERSION_STATE_INVALID VERSION_STALE VERSION_GLOBAL_STALE VERSION_COMPILE_FAILED VERSION_STAGE_FAILED VERSION_VERIFY_FAILED VERSION_COMMIT_FAILED EDIT_INTENT_FAILED BACKUP_RECOVERY_REQUIRED unknown deadline_exceeded cancelled DNS_RESOLVER_UNAVAILABLE DNS_EMPTY_RESPONSE DNS_NO_ANSWER PROXY_UNAVAILABLE PROBE_UNEXPECTED_HTTP_STATUS ECONNREFUSED ECONNRESET ETIMEDOUT ENETUNREACH EHOSTUNREACH EACCES EADDRINUSE EADDRNOTAVAIL TLS_CERTIFICATE TLS_HANDSHAKE_FAILED NATIVE_STOP_SNAPSHOT_PENDING NATIVE_EVIDENCE_SUPERSEDED NATIVE_EVIDENCE_SCOPE_MISMATCH NATIVE_EVENTS_TRUNCATED NATIVE_EVENT_INVALID NATIVE_EVENTS_UNAVAILABLE CONTROLLER_PROBE_UNCONFIRMED VPN_SESSION_UNCONFIRMED SERVICE_BIND_FAILED STOP_NOT_CONFIRMED START_SUPERSEDED AUTHORIZATION_FAILED OPTIONAL_MODEL_UNAVAILABLE OPTIONAL_PANEL_UNAVAILABLE TUN_DESTROY_FAILED CORE_STOP_FAILED TUN_CREATE_FAILED PROTECT_FAILED GEODATA_PREPARE_FAILED SMART_MODEL_PREPARE_FAILED PANEL_ASSETS_PREPARE_FAILED CORE_INITIALIZE_FAILED CONFIGURATION_PREPARE_FAILED CORE_START_FAILED LATE_TUN_DESTROY_FAILED"
	for _, v := range strings.Fields(fixed) {
		if value == v {
			return value, true
		}
	}
	return "unknown", false
}

func diagnosticPublicConfigValue(key, value string) bool {
	vocabulary := ""
	switch strings.ToLower(key) {
	case "type":
		vocabulary = diagnosticProxyTypes
	case "mode":
		vocabulary = "rule global direct region all"
	case "enhanced-mode":
		vocabulary = "fake-ip redir-host"
	case "log-level", "loglevel":
		vocabulary = "debug info warning error silent"
	}
	return vocabulary != "" && diagnosticEnum(value, vocabulary) != "unknown"
}

func (s *diagnosticStore) logFailure(payload string) *diagnosticError {
	message := s.text(payload)
	out := &diagnosticError{Kind: "core_log", Message: message, DetailOmitted: message == "DETAIL_OMITTED_REDACTION_CAPACITY"}
	// A classification of the error suffix, not an invented numeric errno.
	suffix := payload
	if i := strings.LastIndex(payload, "error:"); i >= 0 {
		suffix = payload[i+6:]
	}
	lower := strings.ToLower(suffix)
	for _, pair := range [][2]string{{"connection refused", "connection_refused"}, {"econnrefused", "connection_refused"}, {"context deadline exceeded", "timeout"}, {"i/o timeout", "timeout"}, {"certificate", "tls_certificate"}, {"tls handshake", "tls_handshake"}, {"connection reset", "connection_reset"}} {
		if strings.Contains(lower, pair[0]) {
			out.Condition = pair[1]
			break
		}
	}
	return out
}
