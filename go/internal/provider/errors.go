package provider

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/zendev-sh/goai"
)

// Error classification (seam ⑤ + core/common's LlmErrorKind). The kind decides
// retry: only timeout/network are retryable; everything else — including the
// context overflow carried by a 400 body saying "prompt is too long" — ends
// the turn (the loop layer detects overflow from the verbatim message text
// and triggers compaction).
type LlmErrorKind string

const (
	KindTimeout LlmErrorKind = "timeout"
	KindNetwork LlmErrorKind = "network"
	KindAuth    LlmErrorKind = "auth"
	KindModel   LlmErrorKind = "model"
	KindAborted LlmErrorKind = "aborted"
	KindUnknown LlmErrorKind = "unknown"
)

// StopCause strings mirror core/common StopCause::name; "" = no cause.
const (
	CauseUser    = "user"
	CauseTimeout = "timeout"
	CauseNetwork = "network"
)

// IsRetryable: retrying helps for network jitter and timeouts; auth / bad
// params fail identically every time.
func IsRetryable(kind LlmErrorKind) bool {
	return kind == KindTimeout || kind == KindNetwork
}

// LlmFailure is the failure the effect hands back (MoonBit's llm.failed
// payload): message text, kind, and optional stop cause.
type LlmFailure struct {
	Error string
	Kind  LlmErrorKind
	Cause string
}

// IsContextOverflow reports whether a message indicates a context-window
// overflow. The pattern table is goai's (adopted as an upgrade over MoonBit's
// hand list, plan §2 X5).
func IsContextOverflow(message string) bool {
	return goai.IsOverflow(message)
}

// classifyLlmError guesses the kind from an error string (core/common
// classify_llm_error; order matters: network before aborted — ECONNABORTED is
// a connection error, not a user interrupt).
func classifyLlmError(errText string) LlmErrorKind {
	text := strings.ToLower(errText)
	switch {
	case containsAny(text, []string{
		"network", "fetch failed", "econnreset", "econnrefused", "econnaborted",
		"socket hang up", "enotfound", "connection error", "connection refused",
		"connection reset", "connection closed", "网络",
	}):
		return KindNetwork
	case strings.Contains(text, "abort"):
		return KindAborted
	case containsAny(text, []string{"timeout", "timed out", "超时"}):
		return KindTimeout
	case containsAny(text, []string{"unauthorized", "forbidden", "api key", "401", "403", "鉴权"}):
		return KindAuth
	case containsAny(text, []string{"model", "模型"}):
		return KindModel
	default:
		return KindUnknown
	}
}

// ClassifyTransport maps transport-layer failures; unknown falls to network
// (connection drop wording is endlessly varied, and jitter is the safe bet).
func ClassifyTransport(message string) LlmErrorKind {
	kind := classifyLlmError(message)
	if kind == KindUnknown {
		return KindNetwork
	}
	return kind
}

// ClassifyUpstreamError classifies an in-stream error event: no status code
// to go by, and gateways pass upstream wording through verbatim — only
// Timeout is recognized, everything else is retryable network.
func ClassifyUpstreamError(message string) LlmErrorKind {
	if classifyLlmError(message) == KindTimeout {
		return KindTimeout
	}
	return KindNetwork
}

// ClassifyStatus maps an HTTP status code to a kind. 429 and 5xx are
// retryable network (pi's retry rule); 402 billing → auth; 408 → timeout;
// 404/413 → model; 400/422 → model (including the overflow 400 — the verbatim
// body text stays in the message for the loop's compaction trigger).
func ClassifyStatus(code int, body string) LlmErrorKind {
	switch {
	case code == 401 || code == 403 || code == 402:
		return KindAuth
	case code == 408:
		return KindTimeout
	case code == 404 || code == 413:
		return KindModel
	case code == 429 || code >= 500:
		return KindNetwork
	case code == 400 || code == 422:
		return KindModel
	case strings.Contains(strings.ToLower(body), "timeout"):
		return KindTimeout
	default:
		return KindUnknown
	}
}

// truncate400 caps a raw error body at 400 runes when it exceeds that
// (MoonBit truncates at 400 UTF-16 units; rune-truncation is the registered
// appendix C improvement and keeps the result valid UTF-8 for multi-byte
// bodies). Bodies within the cap pass through unchanged.
func truncate400(text string) string {
	runes := 0
	for idx := range text {
		runes++
		if runes > 400 {
			return text[:idx] + "…"
		}
	}
	return text
}

// HTTPFailure renders a non-2xx response (seam ⑤). The OpenAI branch is the
// verbatim MoonBit wording; the Anthropic branch parses the
// {"error":{"type","message"}} envelope into "http <code>: <type>: <message>"
// (magpie's 404 has no type → message only; a non-JSON body → truncated
// verbatim). error.message must reach the text untouched: the loop's overflow
// detection keys on "prompt is too long". error.type refines retryability:
// overloaded / rate limit are network regardless of the status code.
func HTTPFailure(protocol Protocol, code int, body string) (string, LlmErrorKind) {
	if protocol != ProtocolAnthropicMessages {
		return "http " + fmt.Sprint(code) + ": " + truncate400(body), ClassifyStatus(code, body)
	}
	etype := ""
	message := ""
	var parsed map[string]any
	if err := json.Unmarshal([]byte(body), &parsed); err == nil {
		if errObj, ok := fieldObject(parsed, "error"); ok {
			etype, _ = fieldString(errObj, "type")
			message = fieldStringOr(errObj, "message")
		}
	}
	var text string
	if etype != "" {
		text = "http " + fmt.Sprint(code) + ": " + etype + ": " + message
	} else {
		rest := truncate400(body)
		if message != "" {
			rest = message
		}
		text = "http " + fmt.Sprint(code) + ": " + rest
	}
	kind := ClassifyStatus(code, body)
	switch etype {
	case "overloaded_error", "rate_limit_error":
		kind = KindNetwork
	case "timeout_error":
		kind = KindTimeout
	}
	return text, kind
}

// FormatSeconds renders milliseconds the way the MoonBit messages do
// (600 → "0.6", 120000 → "120").
func FormatSeconds(ms int64) string {
	return fmt.Sprintf("%g", float64(ms)/1000.0)
}

// ErrorContext is the shared prefix of failure messages (#59 wording):
// provider/model, attempt n of m, seconds waited so far.
func ErrorContext(providerName, modelID string, startedAt time.Time, attempt, maxAttempt int) string {
	elapsed := fmt.Sprintf("%g", time.Since(startedAt).Seconds())
	return fmt.Sprintf("（%s/%s 第 %d/%d 次尝试，已等 %ss）：", providerName, modelID, attempt, maxAttempt, elapsed)
}

// Hints appended to timeout failures, split by which guard fired (review m1).
const (
	HintIdle  = "可调大 --idle-timeout <秒>（可小数）"
	HintTTFT  = "可调大 --idle-timeout <秒>（可小数；TTFT 与流上空闲共用这一预算）"
	HintTotal = "可调大 --max-call-time <秒>（可小数）或设 0 关闭"
)

// TruncationError is the failure text for a stream that ended "improperly",
// per protocol: openai waits for finish/[DONE], anthropic for message_stop.
func TruncationError(protocol Protocol) string {
	if protocol == ProtocolAnthropicMessages {
		return "stream ended before message_stop"
	}
	return "stream ended before finish/[DONE]"
}
