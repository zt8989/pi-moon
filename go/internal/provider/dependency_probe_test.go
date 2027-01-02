package provider

import "testing"

// The probe proves the pinned goai tag resolves and its core types behave as
// the plan's appendix B describes; phase-1 code replaces it.

func TestDependencyProbeShape(t *testing.T) {
	probe := NewDependencyProbe("system prompt", 8192)
	if probe.Params.System != "system prompt" {
		t.Fatalf("Params.System = %q", probe.Params.System)
	}
	if probe.Params.MaxOutputTokens != 8192 {
		t.Fatalf("Params.MaxOutputTokens = %d", probe.Params.MaxOutputTokens)
	}
	if v, ok := probe.Params.ProviderOptions["useResponsesAPI"]; !ok || v != false {
		t.Fatalf("ProviderOptions[useResponsesAPI] = %v, %v; want false, true", v, ok)
	}
	if probe.Usage.InputTokens != 0 || probe.Usage.CacheReadTokens != 0 || probe.Usage.CacheWriteTokens != 0 ||
		probe.Usage.OutputTokens != 0 || probe.Usage.ReasoningTokens != 0 || probe.Usage.TotalTokens != 0 {
		t.Fatal("Usage should start zeroed across all six fields")
	}
	if probe.Anthropic == nil || probe.OpenAIChat == nil {
		t.Fatal("both protocol lines must construct")
	}
	if id := probe.Anthropic.ModelID(); id != "claude-probe" {
		t.Fatalf("Anthropic.ModelID() = %q", id)
	}
	if id := probe.OpenAIChat.ModelID(); id != "gpt-probe" {
		t.Fatalf("OpenAIChat.ModelID() = %q", id)
	}
}

func TestIsContextOverflow(t *testing.T) {
	overflows := []string{
		"prompt is too long: 250000 tokens > 200000 maximum",
		"input is too long for requested model",
		"exceeds the context window",
		"maximum context length is 128000 tokens",
	}
	for _, m := range overflows {
		if !IsContextOverflow(m) {
			t.Fatalf("IsContextOverflow(%q) = false, want true", m)
		}
	}
	for _, m := range []string{"connection reset by peer", "401 unauthorized", "rate limit exceeded"} {
		if IsContextOverflow(m) {
			t.Fatalf("IsContextOverflow(%q) = true, want false", m)
		}
	}
}
