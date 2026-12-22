package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"syscall"
	"testing"

	MHTTP "github.com/metacubex/http"
	"github.com/metacubex/http/httptest"
	"github.com/metacubex/mihomo/log"
)

func TestLogRedactorPrivacyAndBounds(t *testing.T) {
	r := newLogRedactor()
	r.registerPrivateConfig(map[string]any{
		"proxies": []any{map[string]any{
			"name": "PrivateNode", "password": "PrivatePassword", "uuid": "PrivateUUID",
			"server": "private.proxy.test", "ws-opts": map[string]any{"headers": map[string]any{"X-Auth": "PrivateHeader"}},
		}},
	})
	input := "dial PrivateNode https://user:pass@private.test/path?token=query PrivatePassword PrivateUUID PrivateHeader 198.51.100.2 [2001:db8::1] Authorization: Bearer synthetic-token"
	output := r.text(input)
	for _, value := range []string{"PrivateNode", "PrivatePassword", "PrivateUUID", "PrivateHeader", "private.proxy.test", "198.51.100.2", "2001:db8::1", "synthetic-token", "user:pass"} {
		if strings.Contains(output, value) {
			t.Fatalf("private value %q survived redaction: %s", value, output)
		}
	}
	if output == "" {
		t.Fatal("redaction dropped the whole line")
	}
	if !strings.Contains(r.text("Authorization: Basic abc\r\nNEXT_PUBLIC"), "NEXT_PUBLIC") {
		t.Fatal("authorization redaction consumed the next line")
	}
	if (&logRedactor{}).text("secret") != "DETAIL_OMITTED_REDACTION_UNAVAILABLE" {
		t.Fatal("unready redactor did not fail closed")
	}

	limited := newLogRedactor()
	limited.privateSet = map[string]string{}
	limited.privateBytes = 8 * 1024 * 1024
	limited.registerPrivateConfig(map[string]any{"password": "CapacitySecret"})
	if limited.text("CapacitySecret") != "DETAIL_OMITTED_REDACTION_CAPACITY" {
		t.Fatal("capacity limit did not omit free text")
	}

	var group sync.WaitGroup
	group.Add(2)
	go func() {
		defer group.Done()
		for i := 0; i < 500; i++ {
			r.registerPrivateConfig(map[string]any{"name": fmt.Sprintf("ConcurrentNode-%d", i%20)})
		}
	}()
	go func() {
		defer group.Done()
		for i := 0; i < 500; i++ {
			_ = r.text("ConcurrentNode-3 https://example.invalid/path?token=x")
		}
	}()
	group.Wait()

	causes := r.failure(fmt.Errorf("outer: %w", context.DeadlineExceeded), 0)
	if causes == nil || causes.Code == "" || len(causes.Causes) != 1 || causes.Causes[0].Code != "deadline_exceeded" {
		t.Fatalf("failure code/causes lost: %+v", causes)
	}
	joined := r.failure(fmt.Errorf("root: %w", &netOpError{err: syscall.ECONNREFUSED}), 0)
	if joined.Code == "" && len(joined.Causes) == 0 {
		t.Fatal("errno cause lost")
	}
}

type netOpError struct{ err error }

func (e *netOpError) Error() string { return "dial: " + e.err.Error() }
func (e *netOpError) Unwrap() error { return e.err }

func TestOrdinaryLogLevelConcurrency(t *testing.T) {
	old := ordinaryLogLevel()
	defer setOrdinaryLogLevel(old)
	setOrdinaryLogLevel(log.WARNING)
	if ordinaryLogEnabled(log.INFO) || !ordinaryLogEnabled(log.WARNING) || !ordinaryLogEnabled(log.ERROR) {
		t.Fatal("default warning threshold changed")
	}
	var group sync.WaitGroup
	group.Add(2)
	go func() {
		defer group.Done()
		for i := 0; i < 1000; i++ {
			setOrdinaryLogLevel(log.DEBUG)
			setOrdinaryLogLevel(log.WARNING)
		}
	}()
	go func() {
		defer group.Done()
		for i := 0; i < 1000; i++ {
			_ = ordinaryLogEnabled(log.INFO)
			_ = ordinaryLogEnabled(log.WARNING)
		}
	}()
	group.Wait()
	setOrdinaryLogLevel(log.INFO)
	if !ordinaryLogEnabled(log.INFO) || ordinaryLogEnabled(log.DEBUG) {
		t.Fatal("updated ordinary threshold not applied")
	}
}

func TestDiagnosticCheckDNSOnly(t *testing.T) {
	handler := MHTTP.HandlerFunc(getDiagnosticCheck)
	for _, kind := range []string{"connection", "delay", "bandwidth", "unknown"} {
		req := httptest.NewRequest(MHTTP.MethodPost, "/ohos/diagnostics/check", strings.NewReader(`{"kind":"`+kind+`"}`))
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		if rec.Code != 400 {
			t.Fatalf("removed diagnostic kind %q returned %d", kind, rec.Code)
		}
	}
	req := httptest.NewRequest(MHTTP.MethodPost, "/ohos/diagnostics/check", strings.NewReader(`{"kind":"dns"}`))
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != 200 {
		t.Fatalf("dns check status %d", rec.Code)
	}
	var result diagnosticCheckResult
	if err := json.Unmarshal(rec.Body.Bytes(), &result); err != nil {
		t.Fatal(err)
	}
	if result.Kind != "dns" || result.Stage != "precondition" || result.Outcome != "skipped" || result.Reason != "core_not_ready" {
		t.Fatalf("unexpected DNS check result: %+v", result)
	}
}
