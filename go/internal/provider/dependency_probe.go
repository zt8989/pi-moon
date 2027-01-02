// Package provider will port core/provider: pi-shaped config, protocol
// seams, the goai wrapper, compat injection, stream accumulation, usage
// accounting and error classification (plan §1.2, phase 1). Phase 0 only
// pins the goai dependency behind DependencyProbe so a bad tag upgrade fails
// here instead of inside wrapper code.
package provider

import (
	"github.com/zendev-sh/goai"
	"github.com/zendev-sh/goai/provider"
	"github.com/zendev-sh/goai/provider/anthropic"
	"github.com/zendev-sh/goai/provider/openai"
)

// DependencyProbe is a compile-time handle on the goai surface the phase-1
// wrapper builds on: both protocol lines (anthropic-messages and
// openai-completions), the request params shape, six-field usage, and the
// overflow classifier.
type DependencyProbe struct {
	Params     provider.GenerateParams
	Usage      provider.Usage
	Anthropic  provider.LanguageModel
	OpenAIChat provider.LanguageModel
}

// NewDependencyProbe constructs the two protocol lines the way the phase-1
// wrapper must: explicit base URL and API key, never env fallback (plan
// §4.3 item 2). Construction performs no network I/O; the probe URLs point
// at a closed port and are never dialed.
func NewDependencyProbe(system string, maxTokens int) DependencyProbe {
	return DependencyProbe{
		Params: provider.GenerateParams{
			System:          system,
			MaxOutputTokens: maxTokens,
			ProviderOptions: map[string]any{"useResponsesAPI": false},
		},
		Anthropic: anthropic.Chat("claude-probe",
			anthropic.WithAPIKey("probe-key"),
			anthropic.WithBaseURL("http://127.0.0.1:9/probe")),
		OpenAIChat: openai.Chat("gpt-probe",
			openai.WithAPIKey("probe-key"),
			openai.WithBaseURL("http://127.0.0.1:9/probe"),
			openai.WithHeaders(map[string]string{"x-pi-moon-probe": "1"})),
	}
}

// IsContextOverflow reports whether an upstream error message indicates a
// context-window overflow. Phase 1 adopts goai's pattern table as the
// overflow classifier, an upgrade over MoonBit's hand list (plan §2 X5).
func IsContextOverflow(message string) bool {
	return goai.IsOverflow(message)
}
