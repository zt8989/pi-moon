package provider

import (
	"strings"
	"testing"
	"unicode/utf8"
)

func TestClassifyStatusTable(t *testing.T) {
	cases := []struct {
		code int
		kind LlmErrorKind
	}{
		{401, KindAuth}, {403, KindAuth}, {402, KindAuth},
		{408, KindTimeout},
		{404, KindModel}, {413, KindModel},
		{429, KindNetwork}, {500, KindNetwork}, {502, KindNetwork}, {529, KindNetwork},
		{400, KindModel}, {422, KindModel},
		{418, KindUnknown},
	}
	for _, c := range cases {
		if got := ClassifyStatus(c.code, ""); got != c.kind {
			t.Fatalf("ClassifyStatus(%d) = %s, want %s", c.code, got, c.kind)
		}
	}
	// A body mentioning timeout upgrades an ambiguous status to Timeout.
	if got := ClassifyStatus(418, `{"message":"request timeout"}`); got != KindTimeout {
		t.Fatalf("body timeout: %s", got)
	}
}

func TestIsRetryable(t *testing.T) {
	for kind, want := range map[LlmErrorKind]bool{
		KindTimeout: true, KindNetwork: true,
		KindAuth: false, KindModel: false, KindAborted: false, KindUnknown: false,
	} {
		if got := IsRetryable(kind); got != want {
			t.Fatalf("IsRetryable(%s) = %v", kind, got)
		}
	}
}

func TestHTTPFailureAnthropicEnvelope(t *testing.T) {
	// type + message → "http N: <type>: <message>"; overloaded/rate_limit are
	// network regardless of the status code.
	text, kind := HTTPFailure(ProtocolAnthropicMessages, 529,
		`{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}`)
	if text != "http 529: overloaded_error: Overloaded" {
		t.Fatalf("text = %q", text)
	}
	if kind != KindNetwork || !IsRetryable(kind) {
		t.Fatalf("kind = %s", kind)
	}

	text, kind = HTTPFailure(ProtocolAnthropicMessages, 429,
		`{"type":"error","error":{"type":"rate_limit_error","message":"Rate limited"}}`)
	if text != "http 429: rate_limit_error: Rate limited" || kind != KindNetwork {
		t.Fatalf("rate limit: %q %s", text, kind)
	}

	if _, kind = HTTPFailure(ProtocolAnthropicMessages, 504,
		`{"type":"error","error":{"type":"timeout_error","message":"upstream timeout"}}`); kind != KindTimeout {
		t.Fatalf("timeout_error kind: %s", kind)
	}

	// 401 envelope → auth.
	_, kind = HTTPFailure(ProtocolAnthropicMessages, 401,
		`{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}`)
	if kind != KindAuth {
		t.Fatalf("auth kind: %s", kind)
	}

	// Envelope without type (magpie 404) → message only.
	text, _ = HTTPFailure(ProtocolAnthropicMessages, 404,
		`{"error":{"message":"not found"}}`)
	if text != "http 404: not found" {
		t.Fatalf("no type: %q", text)
	}

	// Non-JSON body → verbatim, truncated at 400 chars.
	text, _ = HTTPFailure(ProtocolAnthropicMessages, 502, "bad gateway")
	if text != "http 502: bad gateway" {
		t.Fatalf("raw body: %q", text)
	}
}

func TestHTTPFailureOverflowKeepsMessageVerbatim(t *testing.T) {
	// The 400 overflow body: kind is Model (non-retryable) and the message
	// text must keep "prompt is too long" — the loop's compaction trigger.
	body := `{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 250000 tokens > 200000 maximum"}}`
	text, kind := HTTPFailure(ProtocolAnthropicMessages, 400, body)
	if kind != KindModel || IsRetryable(kind) {
		t.Fatalf("overflow kind: %s", kind)
	}
	if !IsContextOverflow(text) {
		t.Fatalf("overflow text must stay detectable: %q", text)
	}
}

func TestHTTPFailureOpenAIWording(t *testing.T) {
	text, kind := HTTPFailure(ProtocolOpenaiCompletions, 401, `{"error":{"message":"Incorrect API key"}}`)
	if text != `http 401: {"error":{"message":"Incorrect API key"}}` {
		t.Fatalf("openai text: %q", text)
	}
	if kind != KindAuth {
		t.Fatalf("openai kind: %s", kind)
	}
}

func TestClassifyTransport(t *testing.T) {
	cases := map[string]LlmErrorKind{
		"connection refused":               KindNetwork,
		"ECONNRESET during read":           KindNetwork,
		"socket hang up":                   KindNetwork,
		"operation was canceled/aborted":   KindAborted,
		"deadline exceeded: timeout":       KindTimeout,
		"401 unauthorized from gateway":    KindAuth,
		"model not found":                  KindModel,
		"dial tcp: no such host (mystery)": KindNetwork, // unknown → network (safe retry)
	}
	for text, want := range cases {
		if got := ClassifyTransport(text); got != want {
			t.Fatalf("ClassifyTransport(%q) = %s, want %s", text, got, want)
		}
	}
}

func TestClassifyUpstreamError(t *testing.T) {
	// Gateways pass upstream wording through; only timeout is recognized.
	if got := ClassifyUpstreamError("Model is overloaded"); got != KindNetwork {
		t.Fatalf("overloaded upstream: %s", got)
	}
	if got := ClassifyUpstreamError("Upstream request aborted"); got != KindNetwork {
		t.Fatalf("aborted upstream must not look like a user abort: %s", got)
	}
	if got := ClassifyUpstreamError("request timed out after 30s"); got != KindTimeout {
		t.Fatalf("timeout upstream: %s", got)
	}
}

func TestFormatSeconds(t *testing.T) {
	if FormatSeconds(600) != "0.6" || FormatSeconds(120000) != "120" || FormatSeconds(1500) != "1.5" {
		t.Fatalf("format: %q %q %q", FormatSeconds(600), FormatSeconds(120000), FormatSeconds(1500))
	}
}

func TestTruncate400KeepsValidUTF8(t *testing.T) {
	// 500 CJK runes = 1500 bytes: the cut lands on a rune boundary and the
	// result stays valid UTF-8 (appendix C #2's rune-truncation improvement).
	body := strings.Repeat("错", 500)
	out := truncate400(body)
	if !utf8.ValidString(out) {
		t.Fatalf("truncated body is not valid UTF-8: %d bytes", len(out))
	}
	if !strings.HasSuffix(out, "…") || utf8.RuneCountInString(out) != 401 {
		t.Fatalf("truncated = %d runes, want 401 (400 + ellipsis)", utf8.RuneCountInString(out))
	}
	// Within the cap (including pure multi-byte bodies) passes through —
	// MoonBit length(300 CJK) = 300 UTF-16 units ≤ 400 → unchanged.
	within := strings.Repeat("错", 300)
	if truncate400(within) != within {
		t.Fatal("bodies within the cap must pass through unchanged")
	}
	if truncate400("short") != "short" {
		t.Fatal("short bodies pass through")
	}
}
