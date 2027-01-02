package provider

import (
	"reflect"
	"strings"
	"testing"
)

func openaiModel(format string, effort bool, levelMap map[string]string, hasMap bool) *ResolvedProvider {
	m := PiModelInfo{
		ID:                  "m",
		Reasoning:           true,
		Compat:              ModelCompat{ThinkingFormat: format, SupportsReasoningEffort: effort},
		ThinkingLevelMap:    levelMap,
		HasThinkingLevelMap: hasMap,
	}
	return &ResolvedProvider{Model: m, ThinkingLevel: "high"}
}

func TestOpenAIInjectByFormat(t *testing.T) {
	// deepseek / zai: thinking {type:enabled} + reasoning_effort (when effort
	// is supported).
	inject := OpenAIInject(openaiModel("deepseek", true, nil, false), ChatOptions{})
	want := map[string]any{
		"thinking":         map[string]any{"type": "enabled"},
		"reasoning_effort": "high",
	}
	if !reflect.DeepEqual(inject, want) {
		t.Fatalf("deepseek: %+v", inject)
	}

	// zai without reasoning_effort support: only the thinking switch.
	inject = OpenAIInject(openaiModel("zai", false, nil, false), ChatOptions{})
	if !reflect.DeepEqual(inject, map[string]any{"thinking": map[string]any{"type": "enabled"}}) {
		t.Fatalf("zai: %+v", inject)
	}

	// qwen: enable_thinking boolean.
	inject = OpenAIInject(openaiModel("qwen", true, nil, false), ChatOptions{})
	if !reflect.DeepEqual(inject, map[string]any{"enable_thinking": true, "reasoning_effort": "high"}) {
		t.Fatalf("qwen: %+v", inject)
	}

	// openrouter: reasoning.effort, "none" when off.
	inject = OpenAIInject(openaiModel("openrouter", true, nil, false), ChatOptions{})
	if !reflect.DeepEqual(inject, map[string]any{"reasoning": map[string]any{"effort": "high"}}) {
		t.Fatalf("openrouter: %+v", inject)
	}
	off := ChatOptions{ThinkingLevel: "off"}
	inject = OpenAIInject(openaiModel("openrouter", true, nil, false), off)
	if !reflect.DeepEqual(inject, map[string]any{"reasoning": map[string]any{"effort": "none"}}) {
		t.Fatalf("openrouter off: %+v", inject)
	}

	// together: reasoning.enabled.
	inject = OpenAIInject(openaiModel("together", true, nil, false), ChatOptions{})
	if !reflect.DeepEqual(inject, map[string]any{"reasoning": map[string]any{"enabled": true}, "reasoning_effort": "high"}) {
		t.Fatalf("together: %+v", inject)
	}

	// string-thinking: thinking as a bare string, nothing when off.
	inject = OpenAIInject(openaiModel("string-thinking", false, nil, false), ChatOptions{})
	if !reflect.DeepEqual(inject, map[string]any{"thinking": "high"}) {
		t.Fatalf("string-thinking: %+v", inject)
	}
	inject = OpenAIInject(openaiModel("string-thinking", false, nil, false), off)
	if inject != nil {
		t.Fatalf("string-thinking off must inject nothing: %+v", inject)
	}

	// default (openai): reasoning_effort only.
	inject = OpenAIInject(openaiModel("openai", true, nil, false), ChatOptions{})
	if !reflect.DeepEqual(inject, map[string]any{"reasoning_effort": "high"}) {
		t.Fatalf("default: %+v", inject)
	}
}

func TestOpenAIInjectLevelOff(t *testing.T) {
	// off with no map: deepseek sends thinking disabled; qwen sends false.
	inject := OpenAIInject(openaiModel("deepseek", true, nil, false), ChatOptions{ThinkingLevel: "off"})
	if !reflect.DeepEqual(inject, map[string]any{"thinking": map[string]any{"type": "disabled"}}) {
		t.Fatalf("deepseek off: %+v", inject)
	}
	inject = OpenAIInject(openaiModel("qwen", true, nil, false), ChatOptions{ThinkingLevel: "off"})
	if !reflect.DeepEqual(inject, map[string]any{"enable_thinking": false}) {
		t.Fatalf("qwen off: %+v", inject)
	}
	// default off with no mapping sends nothing (value "off" → skip).
	inject = OpenAIInject(openaiModel("openai", true, nil, false), ChatOptions{ThinkingLevel: "off"})
	if inject != nil {
		t.Fatalf("default off: %+v", inject)
	}
}

func TestOpenAIInjectLevelMap(t *testing.T) {
	// Mapping translates the level string.
	m := openaiModel("openai", true, map[string]string{"high": "max"}, true)
	inject := OpenAIInject(m, ChatOptions{})
	if !reflect.DeepEqual(inject, map[string]any{"reasoning_effort": "max"}) {
		t.Fatalf("mapped: %+v", inject)
	}
	// Explicit null for the requested level: inject nothing (do not disguise
	// "unsupported" as "off").
	m = openaiModel("openai", true, map[string]string{"high": ""}, true)
	if inject := OpenAIInject(m, ChatOptions{}); inject != nil {
		t.Fatalf("explicit null: %+v", inject)
	}
	// off mapped to a concrete value keeps effort flowing.
	m = openaiModel("openai", true, map[string]string{"off": "minimal"}, true)
	inject = OpenAIInject(m, ChatOptions{ThinkingLevel: "off"})
	if !reflect.DeepEqual(inject, map[string]any{"reasoning_effort": "minimal"}) {
		t.Fatalf("off mapped: %+v", inject)
	}
}

func TestOpenAIInjectNonReasoning(t *testing.T) {
	r := openaiModel("deepseek", true, nil, false)
	r.Model.Reasoning = false
	if inject := OpenAIInject(r, ChatOptions{}); inject != nil {
		t.Fatalf("non-reasoning model must inject nothing: %+v", inject)
	}
}

func anthropicModel(forceAdaptive bool, levelMap map[string]string, hasMap bool, maxTokens int) *ResolvedProvider {
	return &ResolvedProvider{
		Model: PiModelInfo{
			ID:                  "claude",
			Reasoning:           true,
			MaxTokens:           maxTokens,
			Compat:              ModelCompat{ForceAdaptiveThinking: forceAdaptive},
			ThinkingLevelMap:    levelMap,
			HasThinkingLevelMap: hasMap,
		},
		ThinkingLevel: "high",
	}
}

func TestPlanAnthropicBudget(t *testing.T) {
	var notices []string
	// high → budget 16384 requested; uncapped request: max_tokens defaults to
	// 8192, so the adjust clamps the budget to 7168 (answer keeps 1024+).
	r := anthropicModel(false, nil, false, 0)
	opts := ChatOptionsDefaults()
	plan := PlanAnthropicThinking(r, opts, nil, &notices)
	if !plan.Applied || plan.Adaptive {
		t.Fatalf("plan: %+v", plan)
	}
	if plan.Budget != 7168 || plan.MaxTokens != 8192 {
		t.Fatalf("budget plan: %+v", plan)
	}

	// Explicit --max-tokens is the answer budget: total = answer + budget.
	r = anthropicModel(false, nil, false, 0)
	opts.MaxTokens = 4096
	plan = PlanAnthropicThinking(r, opts, nil, &notices)
	if plan.Budget != 16384 || plan.MaxTokens != 4096+16384 {
		t.Fatalf("answer+budget: %+v", plan)
	}

	// Model cap clamps the total.
	r = anthropicModel(false, nil, false, 10000)
	opts.MaxTokens = 4096
	plan = PlanAnthropicThinking(r, opts, nil, &notices)
	if plan.MaxTokens != 10000 || plan.Budget != 10000-1024 {
		t.Fatalf("clamped: %+v", plan)
	}

	// Tiny cap: thinking cut to 1024 first, cap raised to 2048 when needed.
	r = anthropicModel(false, nil, false, 1500)
	plan = PlanAnthropicThinking(r, opts, nil, &notices)
	if plan.MaxTokens != 2048 || plan.Budget != 1024 {
		t.Fatalf("tiny cap: %+v", plan)
	}
}

func TestPlanAnthropicBudgetLevels(t *testing.T) {
	r := anthropicModel(false, nil, false, 0)
	// Requested budgets; medium and above clamp to 7168 when the uncapped
	// total defaults to 8192 (adjust keeps the official budget < max_tokens
	// constraint).
	for level, budget := range map[string]int{
		"minimal": 1024, "low": 2048, "medium": 7168, "high": 7168, "max": 7168,
	} {
		var notices []string
		plan := PlanAnthropicThinking(r, ChatOptions{ThinkingLevel: level}, nil, &notices)
		if plan.Budget != budget {
			t.Fatalf("level %s budget = %d, want %d", level, plan.Budget, budget)
		}
	}
	// With an explicit answer budget the full table shows up uncapped.
	for level, budget := range map[string]int{
		"minimal": 1024, "low": 2048, "medium": 8192, "high": 16384,
	} {
		var notices []string
		plan := PlanAnthropicThinking(r, ChatOptions{ThinkingLevel: level, MaxTokens: 32768}, nil, &notices)
		if plan.Budget != budget || plan.MaxTokens != 32768+budget {
			t.Fatalf("level %s uncapped budget = %d max = %d", level, plan.Budget, plan.MaxTokens)
		}
	}
}

func TestPlanAnthropicAdaptive(t *testing.T) {
	var notices []string
	// Adaptive + no map: fallback table (high).
	r := anthropicModel(true, nil, false, 0)
	plan := PlanAnthropicThinking(r, ChatOptionsDefaults(), nil, &notices)
	if !plan.Adaptive || plan.Effort != "high" || plan.MaxTokens != DefaultMaxTokens {
		t.Fatalf("adaptive: %+v", plan)
	}
	// Adaptive + map: explicit values win; explicit null → no effort.
	r = anthropicModel(true, map[string]string{"high": "xhigh", "off": ""}, true, 0)
	plan = PlanAnthropicThinking(r, ChatOptionsDefaults(), nil, &notices)
	if plan.Effort != "xhigh" {
		t.Fatalf("adaptive map: %+v", plan)
	}
	r = anthropicModel(true, map[string]string{"high": ""}, true, 0)
	plan = PlanAnthropicThinking(r, ChatOptionsDefaults(), nil, &notices)
	if plan.Effort != "" {
		t.Fatalf("adaptive null: %+v", plan)
	}
	// Minimal/low map to low effort in the fallback.
	r = anthropicModel(true, nil, false, 0)
	plan = PlanAnthropicThinking(r, ChatOptions{ThinkingLevel: "low"}, nil, &notices)
	if plan.Effort != "low" {
		t.Fatalf("adaptive low: %+v", plan)
	}
}

func TestPlanAnthropicOffAndDowngrade(t *testing.T) {
	var notices []string
	// off: no thinking parameter at all.
	r := anthropicModel(false, nil, false, 0)
	plan := PlanAnthropicThinking(r, ChatOptions{ThinkingLevel: "off"}, nil, &notices)
	if plan.Applied || plan.Downgraded {
		t.Fatalf("off: %+v", plan)
	}

	// Tool loop with a bare tool_use: budget mode downgrades with a notice.
	r = anthropicModel(false, nil, false, 0)
	history := []ChatMessage{
		UserMessage(TextBlock("run it")),
		AssistantMsg(ToolCallBlock(ToolCall{ID: "t1", Name: "bash", Arguments: "{}"})),
		ToolResultMsg(ToolResult{ToolCallID: "t1"}),
	}
	plan = PlanAnthropicThinking(r, ChatOptionsDefaults(), history, &notices)
	if plan.Applied || !plan.Downgraded {
		t.Fatalf("downgrade plan: %+v", plan)
	}
	if len(notices) != 1 || notices[0] != "[provider] anthropic: thinking omitted in tool loop (no signed thinking block)" {
		t.Fatalf("notices: %v", notices)
	}

	// Non-reasoning model never thinks.
	r.Model.Reasoning = false
	plan = PlanAnthropicThinking(r, ChatOptionsDefaults(), nil, &notices)
	if plan.Applied {
		t.Fatalf("non-reasoning: %+v", plan)
	}
}

func TestLastAssistantHasBareToolUse(t *testing.T) {
	history := []ChatMessage{
		AssistantMsg(TextBlock("earlier"), ToolCallBlock(ToolCall{ID: "a", Name: "x", Arguments: "{}"})),
		UserMessage(TextBlock("user turn resets")),
		AssistantMsg(TextBlock("no tools here")),
	}
	if lastAssistantHasBareToolUse(history) {
		t.Fatal("last assistant without tool calls must not trigger")
	}
	history = append(history, AssistantMsg(ToolCallBlock(ToolCall{ID: "b", Name: "y", Arguments: "{}"})))
	if !lastAssistantHasBareToolUse(history) {
		t.Fatal("bare tool_use must trigger")
	}
	if lastAssistantHasBareToolUse(nil) {
		t.Fatal("empty history must not trigger")
	}
}

func TestAnthropicMaxTokensFallback(t *testing.T) {
	r := anthropicModel(false, nil, false, 0)
	if got := AnthropicMaxTokens(r, ChatOptions{}); got != DefaultMaxTokens {
		t.Fatalf("fallback = %d", got)
	}
	r.Model.MaxTokens = 7777
	if got := AnthropicMaxTokens(r, ChatOptions{}); got != 7777 {
		t.Fatalf("model cap = %d", got)
	}
	if got := AnthropicMaxTokens(r, ChatOptions{MaxTokens: 33}); got != 33 {
		t.Fatalf("explicit = %d", got)
	}
}

func TestGatewayDiagnostics(t *testing.T) {
	r := &ResolvedProvider{
		Protocol: ProtocolOpenaiCompletions,
		BaseURL:  "https://api.openai.com/v1",
		Model: PiModelInfo{Compat: ModelCompat{
			MaxTokensField:           "max_completion_tokens",
			RequiresToolResultName:   true,
			SupportsUsageInStreaming: true,
		}},
	}
	c := NewClient(r)
	if len(c.Diagnostics) != 1 || !strings.Contains(c.Diagnostics[0], "requiresToolResultName") {
		t.Fatalf("diagnostics: %v", c.Diagnostics)
	}

	// Ignored compat knobs each carry one diagnostic; the wire scheme is
	// deliberately not diagnosed (plain-http gateways are a goai capability).
	r.Model.Compat = ModelCompat{
		RequiresReasoningContent: true,
		SupportsUsageInStreaming: false,
		SupportsDeveloperRole:    true,
	}
	c = NewClient(r)
	if len(c.Diagnostics) != 3 {
		t.Fatalf("three ignored knobs must diagnose: %v", c.Diagnostics)
	}
	joined := strings.Join(c.Diagnostics, "\n")
	for _, want := range []string{"reasoning_content", "stream_options", "developer"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("diagnostics missing %q: %v", want, c.Diagnostics)
		}
	}

	// Anthropic line never carries these.
	r.Protocol = ProtocolAnthropicMessages
	c = NewClient(r)
	if len(c.Diagnostics) != 0 {
		t.Fatalf("anthropic diagnostics: %v", c.Diagnostics)
	}
}
