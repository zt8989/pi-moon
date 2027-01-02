package provider

import "strings"

// Upstream protocol: one enum, dispatched at the goai seam. The wire-format
// seams (request body, SSE decoding, usage, error envelopes) live inside the
// pinned goai tag; this layer only picks the line and carries the pi-moon
// URL seam (§4.2 seam ①) for the Anthropic gateway case.
//
// The discriminant key stays pi's model-level `api`.
type Protocol int

const (
	// ProtocolOpenaiCompletions is the default: /chat/completions wire format.
	ProtocolOpenaiCompletions Protocol = iota
	// ProtocolOpenaiResponses opts into goai's Responses line (phase 1 adds it
	// as opt-in; stateless full-input requests, no previous_response_id/store).
	ProtocolOpenaiResponses
	// ProtocolAnthropicMessages is the Anthropic /v1/messages wire format.
	ProtocolAnthropicMessages
)

// FromAPI maps the `api` discriminant key to a protocol. Unknown keys are
// reported verbatim so Resolve can raise UnsupportedApi with the original
// value. `openai-responses` is accepted here as the phase-1 opt-in third
// protocol (plan §3.1 phase 1); the MoonBit tree still rejects it until its
// own switch lands.
func FromAPI(api string) (Protocol, bool) {
	switch {
	case strings.HasPrefix(api, "openai-completions"):
		return ProtocolOpenaiCompletions, true
	case strings.HasPrefix(api, "openai-responses"):
		return ProtocolOpenaiResponses, true
	case strings.HasPrefix(api, "anthropic-messages"):
		return ProtocolAnthropicMessages, true
	default:
		return 0, false
	}
}

// Name returns the `api` discriminant text (banner / --list-models wording).
func (p Protocol) Name() string {
	switch p {
	case ProtocolOpenaiCompletions:
		return "openai-completions"
	case ProtocolOpenaiResponses:
		return "openai-responses"
	case ProtocolAnthropicMessages:
		return "anthropic-messages"
	default:
		return "unknown"
	}
}

// trimTrailingSlashes normalizes a base URL so the URL seam can test the
// "/v1" suffix; byte-identical to the MoonBit helper of the same name.
func trimTrailingSlashes(url string) string {
	for strings.HasSuffix(url, "/") {
		url = url[:len(url)-1]
	}
	return url
}

// AnthropicURL replicates the MoonBit seam ① for the Anthropic line: a base
// ending in /v1 gets "/messages" appended (gateways reject /v1/v1/messages),
// anything else gets "/v1/messages". goai's default is always base +
// "/v1/messages", so the magpie gateway needs this via WithURLBuilder.
func AnthropicURL(baseURL string) string {
	base := trimTrailingSlashes(baseURL)
	if strings.HasSuffix(base, "/v1") {
		return base + "/messages"
	}
	return base + "/v1/messages"
}

// ChatCompletionsURL replicates the MoonBit openai seam ①: trailing slashes
// tolerated, "/chat/completions" appended without doubling the slash.
func ChatCompletionsURL(baseURL string) string {
	base := trimTrailingSlashes(baseURL)
	return base + "/chat/completions"
}
