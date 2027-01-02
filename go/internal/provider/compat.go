package provider

import (
	"strings"
)

// compat.go: the ModelCompat table → wire parameter planning (§4.2 seam ③).
// Injection goes through goai's public options only: ProviderOptions keys
// pass through verbatim on the OpenAI line (unknown keys are copied into the
// request body by goai) and through the handled `thinking` / `effort` keys on
// the Anthropic line; request-body rewrites that neither can express live in
// the Anthropic BodyTransformer (goaiwrap.go). What neither reaches is
// dropped per X12 with a diagnostic, never patched.

// levelParam resolves one thinking level through the model's map. An explicit
// null ("this level is unsupported") must stay distinct from "no mapping, send
// the level as-is" — the two collapse into different plans.
// Returns: value, hasMapping (key exists), disabled (explicit null).
func levelParam(model PiModelInfo, level string) (value string, disabled bool) {
	if !model.HasThinkingLevelMap {
		return level, false
	}
	mapped, ok := model.ThinkingLevelMap[level]
	if !ok {
		return level, false
	}
	if mapped == "" {
		return "", true
	}
	return mapped, false
}

// isEffortLevel: pi's official effort string set.
func isEffortLevel(value string) bool {
	switch value {
	case "low", "medium", "high", "xhigh", "max":
		return true
	}
	return false
}

// thinkingBudgetFor: level → thinking budget (pi DEFAULT_THINKING_BUDGETS;
// thinkingLevelMap does not participate here, pi's rule too). high / xhigh /
// max all get 16384.
func thinkingBudgetFor(level string) int {
	switch level {
	case "minimal":
		return 1024
	case "low":
		return 2048
	case "medium":
		return 8192
	default:
		return 16384
	}
}

// AnthropicMaxTokens is the no-thinking total cap: explicit --max-tokens >
// model maxTokens > DEFAULT_MAX_TOKENS (the official endpoint requires the
// field; missing it is a 400).
func AnthropicMaxTokens(resolved *ResolvedProvider, opts ChatOptions) int {
	if opts.MaxTokens > 0 {
		return opts.MaxTokens
	}
	if resolved.Model.MaxTokens > 0 {
		return resolved.Model.MaxTokens
	}
	return DefaultMaxTokens
}

// AdjustMaxTokensForThinking is pi's adjustMaxTokensForThinking: --max-tokens
// is the answer budget, the total cap = answer + thinking budget clamped to
// the model cap; when clamping leaves too little, cut thinking first (keep at
// least 1024 answer), then raise the cap to 2048 — preserving the official
// budget_tokens ≥ 1024 and < max_tokens constraints. Returns (budget, maxTokens).
func AdjustMaxTokensForThinking(resolved *ResolvedProvider, opts ChatOptions, budget int) (int, int) {
	maxTokens := 0
	if opts.MaxTokens > 0 {
		base := opts.MaxTokens
		if resolved.Model.MaxTokens > 0 && base+budget > resolved.Model.MaxTokens {
			maxTokens = resolved.Model.MaxTokens
		} else {
			maxTokens = base + budget
		}
	} else if resolved.Model.MaxTokens > 0 {
		maxTokens = resolved.Model.MaxTokens
	} else {
		maxTokens = DefaultMaxTokens
	}
	b := budget
	if maxTokens <= b {
		b = maxTokens - 1024
		if b < 1024 {
			b = 1024
			if maxTokens < 2048 {
				maxTokens = 2048
			}
		}
	}
	return b, maxTokens
}

// lastAssistantHasBareToolUse: the budget-mode downgrade trigger — the last
// assistant carries tool_use without a thinking block (P1 never replays
// thinking signatures, so this always holds inside a tool loop).
func lastAssistantHasBareToolUse(messages []ChatMessage) bool {
	for i := len(messages) - 1; i >= 0; i-- {
		if messages[i].Role != RoleAssistant {
			continue
		}
		for _, b := range messages[i].Blocks {
			if b.Kind == BlockToolCall {
				return true
			}
		}
		return false
	}
	return false
}

// AnthropicThinkingPlan is the Anthropic line's thinking decision, mirroring
// apply_anthropic_thinking. Applied=false means: send no thinking parameter
// (level off, downgraded tool loop) — temperature may then be sent and
// max_tokens uses the plain cap.
type AnthropicThinkingPlan struct {
	Applied bool
	// Adaptive: {type:"adaptive"} + output_config.effort; Budget: budget mode.
	Adaptive   bool
	Budget     int    // budget mode: thinking budget
	Effort     string // adaptive: effort string ("" = none)
	MaxTokens  int    // max_tokens to send (adjusted in budget mode)
	Downgraded bool   // budget mode skipped: tool loop with bare tool_use
	Level      string
}

// PlanAnthropicThinking computes the Anthropic thinking parameter for one
// request. Notices collects the one-time downgrade message (the caller emits
// it once per downgrade occurrence).
func PlanAnthropicThinking(resolved *ResolvedProvider, opts ChatOptions, messages []ChatMessage, notices *[]string) AnthropicThinkingPlan {
	model := resolved.Model
	level := resolved.ThinkingLevelFor(opts.ThinkingLevel)
	if !model.Reasoning || level == "off" {
		return AnthropicThinkingPlan{Level: level}
	}
	if model.Compat.ForceAdaptiveThinking {
		plan := AnthropicThinkingPlan{Applied: true, Adaptive: true, Level: level, MaxTokens: AnthropicMaxTokens(resolved, opts)}
		if mapped, ok := model.ThinkingLevelMap[level]; ok {
			// Explicit null: no effort for this level, the model default applies.
			if mapped != "" && isEffortLevel(mapped) {
				plan.Effort = mapped
			}
		} else {
			switch level {
			case "minimal", "low":
				plan.Effort = "low"
			case "medium":
				plan.Effort = "medium"
			default:
				plan.Effort = "high"
			}
		}
		return plan
	}
	if lastAssistantHasBareToolUse(messages) {
		*notices = append(*notices, "[provider] anthropic: thinking omitted in tool loop (no signed thinking block)")
		return AnthropicThinkingPlan{Downgraded: true, Level: level}
	}
	budget := thinkingBudgetFor(level)
	budget, maxTokens := AdjustMaxTokensForThinking(resolved, opts, budget)
	return AnthropicThinkingPlan{Applied: true, Budget: budget, MaxTokens: maxTokens, Level: level}
}

// OpenAIInject computes the OpenAI-line ProviderOptions for one request,
// mirroring apply_thinking field by field. The injected keys
// (thinking / enable_thinking / reasoning / reasoning_effort) are unknown to
// goai's passthrough filter and reach the wire verbatim. Returns nil when the
// model is not a reasoning model or the level maps to explicit-null.
func OpenAIInject(resolved *ResolvedProvider, opts ChatOptions) map[string]any {
	model := resolved.Model
	if !model.Reasoning {
		return nil
	}
	level := resolved.ThinkingLevelFor(opts.ThinkingLevel)
	enabled := level != "off"
	var param string
	var disabled bool
	if enabled {
		param, disabled = levelParam(model, level)
	} else {
		param, disabled = levelParam(model, "off")
	}
	if disabled {
		// Explicit null: do not disguise "unsupported" as "off".
		return nil
	}
	format := model.Compat.ThinkingFormat
	supportsEffort := model.Compat.SupportsReasoningEffort

	inject := map[string]any{}
	switch format {
	case "deepseek", "zai":
		kind := "disabled"
		if enabled {
			kind = "enabled"
		}
		inject["thinking"] = map[string]any{"type": kind}
		if enabled && supportsEffort {
			inject["reasoning_effort"] = param
		}
	case "qwen":
		inject["enable_thinking"] = enabled
		if enabled && supportsEffort {
			inject["reasoning_effort"] = param
		}
	case "openrouter":
		value := param
		if !enabled {
			value = "none"
		}
		inject["reasoning"] = map[string]any{"effort": value}
	case "together":
		inject["reasoning"] = map[string]any{"enabled": enabled}
		if enabled && supportsEffort {
			inject["reasoning_effort"] = param
		}
	case "string-thinking":
		if enabled {
			inject["thinking"] = param
		}
	default:
		if supportsEffort && (enabled || param != "off") {
			inject["reasoning_effort"] = param
		}
	}
	if len(inject) == 0 {
		return nil
	}
	return inject
}

// GatewayDiagnostics records the X12 degradations a resolved model carries,
// so the CLI can surface them once. Returned at client construction.
func GatewayDiagnostics(resolved *ResolvedProvider) []string {
	var out []string
	if resolved.Protocol == ProtocolOpenaiCompletions || resolved.Protocol == ProtocolOpenaiResponses {
		if resolved.Model.Compat.RequiresToolResultName {
			out = append(out, "[provider] compat.requiresToolResultName 已配置，但 OpenAI 线不再回传工具结果 name 字段（X12：goai OpenAI 线无请求体改写）")
		}
		if strings.HasPrefix(strings.ToLower(resolved.BaseURL), "http://") {
			out = append(out, "[provider] OpenAI 线指向明文 http 网关：兼容网关的请求体改写（空 tools / 工具结果 name）按 X12 舍弃，仅保留官方 https 端点的完整口径")
		}
	}
	return out
}
