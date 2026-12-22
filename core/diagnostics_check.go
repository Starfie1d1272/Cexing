package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
	"time"

	MHTTP "github.com/metacubex/http"
	"github.com/metacubex/mihomo/component/resolver"
	D "github.com/miekg/dns"
)

var diagnosticProbeMu sync.Mutex

type diagnosticCheckInput struct {
	Kind string `json:"kind"`
}
type diagnosticCheckResult struct {
	Kind       string           `json:"kind"`
	Stage      string           `json:"stage"`
	Outcome    string           `json:"outcome"`
	At         string           `json:"at"`
	DurationMS int64            `json:"durationMs"`
	Reason     string           `json:"reason,omitempty"`
	Error      *diagnosticError `json:"error,omitempty"`
	Details    map[string]any   `json:"details,omitempty"`
}

func getDiagnosticCheck(w MHTTP.ResponseWriter, req *MHTTP.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	var input diagnosticCheckInput
	decoder := json.NewDecoder(io.LimitReader(req.Body, 2049))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&input) != nil || decoder.Decode(new(any)) != io.EOF || input.Kind != "dns" {
		controllerError(w, 400, "invalid diagnostic check")
		return
	}
	if !diagnosticProbeMu.TryLock() {
		controllerError(w, 429, "diagnostic check busy")
		return
	}
	defer diagnosticProbeMu.Unlock()
	started := time.Now()
	ctx, cancel := context.WithTimeout(req.Context(), 8*time.Second)
	defer cancel()
	runLock.Lock()
	r := resolver.DefaultResolver
	ready := tunListener != nil
	runLock.Unlock()
	result := diagnosticCheckResult{Kind: input.Kind, At: started.UTC().Format(time.RFC3339Nano)}
	if !ready {
		result.Stage = "precondition"
		result.Outcome = "skipped"
		result.Reason = "core_not_ready"
	} else {
		result.Stage = "dns_exchange"
		result.Outcome = "success"
		result.Details = map[string]any{
			"target": "example_com_A",
			"scope":  "configured_core_resolver",
		}
		if r == nil {
			result.Outcome = "failed"
			result.Error = ordinaryRedactor.failure(errors.New("DNS_RESOLVER_UNAVAILABLE"), 0)
		} else {
			q := new(D.Msg)
			q.SetQuestion("example.com.", D.TypeA)
			answer, err := r.ExchangeContext(ctx, q)
			if err != nil {
				result.Outcome = "failed"
				result.Error = ordinaryRedactor.failure(err, 0)
			} else if answer == nil {
				result.Outcome = "failed"
				result.Error = ordinaryRedactor.failure(errors.New("DNS_EMPTY_RESPONSE"), 0)
			} else {
				result.Details["rcode"] = answer.Rcode
				result.Details["answers"] = len(answer.Answer)
				result.Details["truncated"] = answer.Truncated
				if answer.Rcode != D.RcodeSuccess {
					result.Outcome = "failed"
					result.Error = ordinaryRedactor.failure(fmt.Errorf("DNS_RCODE_%d", answer.Rcode), 0)
				} else if len(answer.Answer) == 0 {
					result.Outcome = "failed"
					result.Error = ordinaryRedactor.failure(errors.New("DNS_NO_ANSWER"), 0)
				}
			}
		}
	}
	result.DurationMS = time.Since(started).Milliseconds()
	_ = json.NewEncoder(w).Encode(result)
}
