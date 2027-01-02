package provider

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"

	"github.com/zendev-sh/goai/provider"
	"github.com/zendev-sh/goai/provider/anthropic"
	"github.com/zendev-sh/goai/provider/openai"
)

// goaiwrap (§4.2): assemble the pinned goai tag's LanguageModel for one
// resolved provider. Dependency discipline: explicit API key + base URL only
// (never env fallback, §4.3 item 2), no fork / vendor / patch; wire-format
// gaps go through ProviderOptions passthrough (OpenAI line) or the Anthropic
// WithURLBuilder / WithBodyTransformer public options, and what they cannot
// express is dropped per X12 with a diagnostic.
//
// The model is built per request: construction is pure (no I/O), and the
// Anthropic BodyTransformer needs per-request state (unattended note, folded
// mid-system blocks, tool-result error flags) that the client-level option
// closure cannot carry.

// callContext carries the per-request state the Anthropic body transformer
// needs on top of what GenerateParams can express.
type callContext struct {
	note       string          // unattended tail note ("" = off)
	midSystem  []string        // mid-history system texts, folded into system
	toolErrors map[string]bool // tool_use_id → is_error
	plan       AnthropicThinkingPlan
}

// transformBody is the Anthropic-line BodyTransformer. It runs after goai
// built the full request body, and reshapes four things the MoonBit wire
// contract requires but goai's native shapes do not deliver:
//
//  1. system: goai emits one text block in an array; pi-moon folds mid-system
//     messages and the unattended note into the same array, then emits a
//     string when a single block results (put_system) — byte-identical with
//     the golden corpus.
//  2. user content: goai always emits block arrays; pi-moon sends plain-text
//     user turns as a bare string.
//  3. tool_result blocks: goai has no is_error; pi-moon always sends it.
//  4. helper ProviderOptions keys (piSystemNote / piSystemBlocks) are
//     stripped — goai would otherwise pass unknown keys through verbatim.
func (c *callContext) transformBody(body map[string]any) map[string]any {
	delete(body, "piSystemNote")
	delete(body, "piSystemBlocks")

	blocks := make([]map[string]any, 0, 2+len(c.midSystem))
	if arr, ok := body["system"].([]map[string]any); ok {
		for _, b := range arr {
			if text, _ := b["text"].(string); text != "" {
				blocks = append(blocks, map[string]any{"type": "text", "text": text})
			}
		}
	} else if s, ok := body["system"].(string); ok && s != "" {
		blocks = append(blocks, map[string]any{"type": "text", "text": s})
	}
	delete(body, "system")
	for _, text := range c.midSystem {
		if text != "" {
			blocks = append(blocks, map[string]any{"type": "text", "text": text})
		}
	}
	if c.note != "" {
		blocks = append(blocks, map[string]any{"type": "text", "text": c.note})
	}
	switch len(blocks) {
	case 0:
		delete(body, "system")
	case 1:
		body["system"] = blocks[0]["text"]
	default:
		body["system"] = blocks
	}

	if msgs, ok := body["messages"].([]map[string]any); ok {
		for _, msg := range msgs {
			role, _ := msg["role"].(string)
			content, ok := msg["content"].([]map[string]any)
			if !ok {
				continue
			}
			allText := len(content) > 0
			var joined strings.Builder
			for _, b := range content {
				t, _ := b["type"].(string)
				if t != "text" {
					allText = false
					break
				}
				text, _ := b["text"].(string)
				joined.WriteString(text)
			}
			if role == "user" && allText {
				// Plain-text user turns travel as a string (flush_user).
				msg["content"] = joined.String()
				continue
			}
			for _, b := range content {
				if t, _ := b["type"].(string); t == "tool_result" {
					id, _ := b["tool_use_id"].(string)
					b["is_error"] = c.toolErrors[id]
				}
			}
		}
	}
	return body
}

// NewClient validates the resolved provider against the phase-1 gateway
// rules and returns a client. Construction performs no I/O; diagnostics
// carry the X12 degradations the caller should surface once.
func NewClient(resolved *ResolvedProvider) *Client {
	return &Client{
		Resolved:    resolved,
		Diagnostics: GatewayDiagnostics(resolved),
	}
}

// Client is one resolved provider's request surface (the phase-2 kernel
// consumes it as the LLM effect).
type Client struct {
	Resolved    *ResolvedProvider
	Diagnostics []string
}

// ModelID is the resolved model id.
func (c *Client) ModelID() string { return c.Resolved.Model.ID }

// buildModel assembles the goai LanguageModel for one call. Explicit
// WithAPIKey + WithSkipEnvResolve keep credentials and addresses sourced from
// pi config only; the anthropic line keeps its env resolution switched off
// entirely (§4.3 item 2). The OpenAI line has no skip option — the documented
// edge (configured baseUrl exactly equal to the official one plus
// OPENAI_BASE_URL set) is a registered known boundary, not a bug.
func (c *Client) buildModel(call *callContext, tap *usageTap) provider.LanguageModel {
	resolved := c.Resolved
	baseURL := trimTrailingSlashes(resolved.BaseURL)
	headers := withAcceptHeader(resolved.Model.Headers)
	modelID := resolved.Model.ID

	switch resolved.Protocol {
	case ProtocolAnthropicMessages:
		opts := []anthropic.Option{
			anthropic.WithAPIKey(resolved.APIKey),
			anthropic.WithBaseURL(baseURL),
			anthropic.WithSkipEnvResolve(),
			anthropic.WithURLBuilder(func(base, _ string, _ bool) string {
				// Seam ①: /v1-suffixed gateways must not become /v1/v1/messages.
				return AnthropicURL(base)
			}),
		}
		if tap != nil {
			// Second-beat usage merge (see sse_tap.go): public option, pass-
			// through transport, no dependency patch.
			opts = append(opts, anthropic.WithHTTPClient(&http.Client{
				Transport: newUsageTapRoundTripper(nil, tap),
			}))
		}
		if len(headers) > 0 {
			opts = append(opts, anthropic.WithHeaders(headers))
		}
		opts = append(opts, anthropic.WithBodyTransformer(call.transformBody))
		return anthropic.Chat(modelID, opts...)

	default: // ProtocolOpenaiCompletions / ProtocolOpenaiResponses
		// maxTokensField maps 1:1 onto goai's forced field choice; an absent
		// compat entry keeps "max_tokens" (false), never the model-id
		// heuristic — pi config is the single source of wire format here.
		opts := []openai.Option{
			openai.WithAPIKey(resolved.APIKey),
			openai.WithBaseURL(baseURL),
			openai.WithUseMaxCompletionTokens(resolved.Model.Compat.MaxTokensField == "max_completion_tokens"),
		}
		if len(headers) > 0 {
			opts = append(opts, openai.WithHeaders(headers))
		}
		return openai.Chat(modelID, opts...)
	}
}

// withAcceptHeader adds the MoonBit wire's Accept header unless the model
// config overrides it. A copy is built so the config map is never mutated.
func withAcceptHeader(headers map[string]string) map[string]string {
	if headers == nil {
		return map[string]string{"Accept": "text/event-stream"}
	}
	if _, ok := headers["Accept"]; ok {
		return headers
	}
	merged := make(map[string]string, len(headers)+1)
	for k, v := range headers {
		merged[k] = v
	}
	merged["Accept"] = "text/event-stream"
	return merged
}

// buildProviderOptions assembles the per-request ProviderOptions: compat
// injection per line, plus the helper keys the Anthropic transformer consumes.
func (c *Client) buildProviderOptions(call *callContext, opts ChatOptions) map[string]any {
	resolved := c.Resolved
	out := map[string]any{}

	switch resolved.Protocol {
	case ProtocolAnthropicMessages:
		plan := call.plan
		if plan.Adaptive {
			th := map[string]any{"type": "adaptive"}
			out["thinking"] = th
			if plan.Effort != "" {
				out["effort"] = plan.Effort
			}
		} else if plan.Budget > 0 {
			out["thinking"] = map[string]any{"type": "enabled", "budgetTokens": plan.Budget}
		}
		if call.note != "" {
			out["piSystemNote"] = call.note
		}
		if len(call.midSystem) > 0 {
			out["piSystemBlocks"] = call.midSystem
		}

	case ProtocolOpenaiCompletions:
		// The Chat Completions line is always explicit: Responses stays off,
		// and structured output stays off so tool definitions match MoonBit's
		// wire shape exactly (no "strict" key on function tools).
		out["useResponsesAPI"] = false
		out["structuredOutputs"] = false
		for k, v := range OpenAIInject(resolved, opts) {
			out[k] = v
		}

	case ProtocolOpenaiResponses:
		// Opt-in third protocol: goai defaults to the Responses line; no
		// previous_response_id / store / goaiAutoPreviousResponseID — requests
		// stay stateless with full input. Thinking injection does not apply:
		// goai's Responses builder maps reasoning natively and pi-moon has no
		// Responses compat table yet.
	}
	return out
}

// toGoaiMessages converts the provider-surface history into goai messages.
// Text blocks of one message pre-join with no separator (MoonBit's
// join_text_blocks); goai's own multi-part join would insert newlines.
func (c *Client) toGoaiMessages(req *ChatRequest, call *callContext) []provider.Message {
	resolved := c.Resolved
	replayReasoning := resolved.Model.Compat.RequiresReasoningContent
	var msgs []provider.Message
	joinText := func(blocks []Block) string {
		out := ""
		for _, b := range blocks {
			if b.Kind == BlockText {
				out += b.Text
			}
		}
		return out
	}

	for _, m := range req.Messages {
		switch m.Role {
		case RoleUser:
			hasImage := false
			for _, b := range m.Blocks {
				if b.Kind == BlockImage {
					hasImage = true
					break
				}
			}
			var content []provider.Part
			if hasImage {
				// Mixed content keeps per-block parts (MoonBit content_parts_json).
				for _, b := range m.Blocks {
					switch b.Kind {
					case BlockText:
						content = append(content, provider.Part{Type: provider.PartText, Text: b.Text})
					case BlockImage:
						content = append(content, provider.Part{Type: provider.PartImage, URL: b.URL})
					}
				}
			} else {
				content = []provider.Part{{Type: provider.PartText, Text: joinText(m.Blocks)}}
			}
			msgs = append(msgs, provider.Message{Role: provider.RoleUser, Content: content})

		case RoleAssistant:
			var content []provider.Part
			if replayReasoning {
				for _, b := range m.Blocks {
					if b.Kind == BlockThinking && b.Text != "" {
						content = append(content, provider.Part{Type: provider.PartReasoning, Text: b.Text})
					}
				}
			}
			if text := joinText(m.Blocks); text != "" {
				content = append(content, provider.Part{Type: provider.PartText, Text: text})
			}
			for _, b := range m.Blocks {
				if b.Kind != BlockToolCall {
					continue
				}
				args := b.Call.Arguments
				if args == "" {
					args = "{}"
				}
				content = append(content, provider.Part{
					Type:       provider.PartToolCall,
					ToolCallID: b.Call.ID,
					ToolName:   b.Call.Name,
					ToolInput:  json.RawMessage(args),
				})
			}
			msgs = append(msgs, provider.Message{Role: provider.RoleAssistant, Content: content})

		case RoleToolResult:
			call.toolErrors[m.Result.ToolCallID] = m.Result.IsError
			msgs = append(msgs, provider.Message{
				Role: provider.RoleTool,
				Content: []provider.Part{{
					Type:       provider.PartToolResult,
					ToolCallID: m.Result.ToolCallID,
					ToolName:   m.Result.ToolName,
					ToolOutput: m.Result.Content,
				}},
			})

		case RoleSystem:
			// Mid-history system: folded into the Anthropic system array;
			// kept in place on the OpenAI lines (MoonBit sends it as a
			// system-role message there; developer role degrades to system —
			// goai has no developer role, appendix C).
			if resolved.Protocol == ProtocolAnthropicMessages {
				call.midSystem = append(call.midSystem, joinText(m.Blocks))
			} else {
				msgs = append(msgs, provider.Message{
					Role:    provider.RoleSystem,
					Content: []provider.Part{{Type: provider.PartText, Text: joinText(m.Blocks)}},
				})
			}
		}
	}
	// Unattended tail note (T23): a trailing system message after the whole
	// history — head and history stay byte-identical so prefix caching still
	// hits; only the new tail is billed. MoonBit appends it last on the
	// OpenAI line (messages_json); the Anthropic line folds it into the
	// system array via the transformer instead.
	if call.note != "" && resolved.Protocol != ProtocolAnthropicMessages {
		msgs = append(msgs, provider.Message{
			Role:    provider.RoleSystem,
			Content: []provider.Part{{Type: provider.PartText, Text: call.note}},
		})
	}
	return msgs
}

func toolDefinition(t PromptToolDefinition) provider.ToolDefinition {
	schema := json.RawMessage(t.Parameters)
	if len(schema) == 0 {
		schema = json.RawMessage("{}")
	} else if !json.Valid(schema) {
		schema = json.RawMessage("{}")
	}
	return provider.ToolDefinition{
		Name:        t.Name,
		Description: t.Description,
		InputSchema: schema,
	}
}

// maxOutputTokensFor: the OpenAI lines omit the field when nothing is set
// (goai: 0 → omitted, MoonBit parity); the Anthropic line always sends one.
func (c *Client) maxOutputTokensFor(call *callContext, opts ChatOptions) int {
	resolved := c.Resolved
	if resolved.Protocol == ProtocolAnthropicMessages {
		if call.plan.Applied {
			// Adaptive: the plain cap; budget mode: the adjusted total.
			return call.plan.MaxTokens
		}
		return AnthropicMaxTokens(resolved, opts)
	}
	if opts.MaxTokens > 0 {
		return opts.MaxTokens
	}
	return resolved.Model.MaxTokens
}

// BuildParams turns one chat request into goai's GenerateParams. notices
// collects one-time stderr-bound messages (thinking downgrade). The
// temperature/thinking mutual exclusion on the Anthropic line follows
// build_anthropic_request_body: temperature only when no thinking parameter
// is sent.
func (c *Client) BuildParams(req *ChatRequest, opts ChatOptions, note string, notices *[]string) (*provider.GenerateParams, *callContext) {
	call := &callContext{
		note:       note,
		toolErrors: map[string]bool{},
	}
	if c.Resolved.Protocol == ProtocolAnthropicMessages {
		call.plan = PlanAnthropicThinking(c.Resolved, opts, req.Messages, notices)
	}
	params := &provider.GenerateParams{
		System:          req.System,
		Messages:        c.toGoaiMessages(req, call),
		MaxOutputTokens: c.maxOutputTokensFor(call, opts),
		Temperature:     opts.Temperature,
		ProviderOptions: c.buildProviderOptions(call, opts),
	}
	for _, t := range req.Tools {
		params.Tools = append(params.Tools, toolDefinition(t))
	}
	if c.Resolved.Protocol == ProtocolAnthropicMessages && call.plan.Applied {
		// The official endpoint rejects temperature together with thinking.
		params.Temperature = nil
	}
	return params, call
}

// doStream is the pinned-dependency entry point: one streaming call, no
// retry (retry lives in the kernel reducer). The tap rides only on the
// Anthropic line (second-beat usage). Production callers go through
// RunChat (stream.go).
func (c *Client) doStream(ctx context.Context, params *provider.GenerateParams, call *callContext, tap *usageTap) (*provider.StreamResult, error) {
	return c.buildModel(call, tap).DoStream(ctx, *params)
}
