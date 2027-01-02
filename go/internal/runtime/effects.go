// effects.go ports core/provider/effect.mbt's kernel-facing halves: the
// effect table wiring that phases 2+ consume, now living kernel-side because
// the frozen phase-1 provider layer has no kernel dependencies.
//
//   - RunAgent (stream_completion's semantics): dispatch llm.started, build
//     the request from the snapshot (unattended tail note rides inside
//     RunChat via hooks.Unattended), fold the Outcome into llm.done /
//     llm.failed. Retry is NOT here — every failure is reported and the
//     reducer decides retry vs give-up (F1: the goai withRetry path is never
//     entered; RunChat calls DoStream directly).
//   - RunTools (run_tools_with_hooks' orchestration): ToolStart → execute →
//     ToolResult per call, ToolBatchDone at the end, and the kernel-owned
//     abort semantics — "用户中断，未执行" synthesized for every call after
//     the interruption point, then an llm.failed(Aborted) to close shop.
//     Each toolCall must end with a result, whatever the host does.
//   - RunCompact: phase 2 keeps the contract and answers
//     compact.failed（本内核没有接入上下文压缩）— the real summarization
//     request lands with the compact phase, same as MoonBit's
//     noop_effect_table default.
package runtime

import (
	"context"
	"time"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/provider"
	"github.com/zt8989/pi-moon/go/internal/state"
)

// NoopEffectTable mirrors noop_effect_table: RunAgent / RunTools are dropped
// (for testing "did wiring fire the right commands"). RunCompact is the
// exception: it answers with a failure, because "compacted halfway with no
// one to finish" would wedge every later input — a failure at least puts the
// state back to idle (conversation untouched).
func NoopEffectTable() EffectTable {
	return EffectTable{
		RunAgent: func(context.Context, state.AgentState, *Dispatch) error { return nil },
		RunTools: func(context.Context, state.AgentState, []message.ToolCall, *Dispatch) error {
			return nil
		},
		RunCompact: func(_ context.Context, _ state.AgentState, d *Dispatch) error {
			return d.Send(action.CompactFailedAction{Data: action.CompactFailedData{
				Error: "本内核没有接入上下文压缩",
			}})
		},
	}
}

// ToolOutcome is one tool's result (phase 3's @tools.ToolOutcome shape; the
// real executors land there).
type ToolOutcome struct {
	Content []message.Content
	IsError bool
}

// ToolRunner executes one tool call. progress streams intermediate output
// (dispatched as tool.progress); the runner returns the FINAL outcome — the
// orchestrator dispatches tool.result itself, so pairing stays in one place.
type ToolRunner func(ctx context.Context, call message.ToolCall, progress func([]message.Content)) ToolOutcome

// ToolRoute is one registration slot of the tool-behavior override chain —
// the seam plugins register into (owner decision, r7 direction: oppi-derived
// behaviors become optional plugins over a pi-shaped core, mirroring how
// oppi replaces built-in tools). Routes are checked in order; the FIRST one
// owning a tool name executes it, overriding every later route and the
// fallback. The core ships no routes: default behavior = the fallback alone.
type ToolRoute struct {
	// Owns reports whether this route takes the named tool.
	Owns func(toolName string) bool
	// Run executes it (failure folds into an is_error outcome, never thrown).
	Run ToolRunner
}

// resolveTool walks the route chain for the first owner, falling back to the
// local executor; nil = nobody claims it (the orchestrator answers 未知工具).
func (cfg KernelConfig) resolveTool(name string) ToolRunner {
	for _, route := range cfg.ToolRoutes {
		if route.Owns != nil && route.Owns(name) && route.Run != nil {
			return route.Run
		}
	}
	return cfg.Tools
}

// clientFor resolves the client for THIS call. With Config set it mirrors
// MoonBit run_agent_effect: resolve per run from the snapshot's current
// provider / model / thinking level, so a mid-session ModelChanged takes
// effect on the very next request (review F2). With only Client set, the
// fixed resolution stands and model switches rebuild the table (the phase-7
// CLI wires that).
func (cfg KernelConfig) clientFor(snap state.AgentState) (*provider.Client, error) {
	if cfg.Config != nil {
		resolved, err := cfg.Config.Resolve(
			snap.Model.Provider, snap.Model.ModelID,
			cfg.Options.APIKey, snap.Model.ThinkingLevel,
		)
		if err != nil {
			return nil, err
		}
		return provider.NewClient(resolved), nil
	}
	return cfg.Client, nil
}

// KernelConfig wires the kernel effects to the phase-1 provider layer.
type KernelConfig struct {
	// Client is a resolved client (provider.NewClient(resolved)). Used as-is
	// when Config is nil; model switches rebuild the table (the phase-7 CLI
	// wires this).
	Client *provider.Client
	// Config enables per-call re-resolution (review F2): with it set, every
	// RunAgent resolves provider / model / thinking from the snapshot's
	// current state — MoonBit effect.mbt:905-949's contract, so /model
	// switches take effect immediately. Exactly one of Client / Config
	// should be set; Config wins.
	Config *provider.PiConfig
	// Options are the per-call knobs (idle timeout, --max-call-time,
	// --max-tokens, ...). Attempt / MaxAttempts are overwritten per run from
	// the state snapshot: the KERNEL owns retry counting; the effect only
	// reads it for error-message context.
	Options provider.ChatOptions
	// Hooks are the render / control callbacks: OnContent / OnThinking write
	// the terminal, Unattended decides the per-turn tail note, OnTick is the
	// safe point between chunks. ShouldAbort is OR-ed with the driver's
	// aborted mirror, so an AbortRequest reduced by any pump stops the
	// stream at the next chunk boundary.
	Hooks provider.ProviderHooks
	// ToolRoutes is the tool-behavior override chain (see ToolRoute) — the
	// plugin seam; the core ships it empty.
	ToolRoutes []ToolRoute
	// Tools is the fallback local executor the route chain lands on; nil
	// answers unclaimed calls with an error result (the real tools land in
	// phase 3).
	Tools ToolRunner
	// AssembleRequest is the request-assembly seam (plugins may rewrite the
	// assembled request — system prompt head/tail and the tool declarations
	// — before it hits the wire; oppi's prompt slimming plugs here). nil =
	// the request is exactly what the state assembles: the system prompt
	// comes from PromptInit/ToolsChanged, the head stays byte-stable.
	AssembleRequest func(snap state.AgentState, req *provider.ChatRequest)
	// Now stamps tool results / progress; injectable for tests. Defaults to
	// the wall clock (milliseconds).
	Now func() int64
}

// KernelEffects builds the effect table for the provider-backed kernel.
func KernelEffects(cfg KernelConfig) EffectTable {
	if cfg.Now == nil {
		cfg.Now = func() int64 { return time.Now().UnixMilli() }
	}
	hooks := providerFillHooks(cfg.Hooks)
	return EffectTable{
		RunAgent: func(ctx context.Context, snap state.AgentState, d *Dispatch) error {
			return runAgentEffect(ctx, cfg, hooks, snap, d)
		},
		RunTools: func(ctx context.Context, snap state.AgentState, calls []message.ToolCall, d *Dispatch) error {
			return runToolsEffect(ctx, cfg, hooks, snap, calls, d)
		},
		RunCompact: func(_ context.Context, _ state.AgentState, d *Dispatch) error {
			return d.Send(action.CompactFailedAction{Data: action.CompactFailedData{
				Error: "本内核没有接入上下文压缩",
			}})
		},
	}
}

// providerFillHooks backfills nil callbacks (same contract as the provider's
// internal fillHooks, which is not exported).
func providerFillHooks(h provider.ProviderHooks) provider.ProviderHooks {
	if h.OnContent == nil {
		h.OnContent = func(string) {}
	}
	if h.OnThinking == nil {
		h.OnThinking = func(string) {}
	}
	if h.ShouldAbort == nil {
		h.ShouldAbort = func() bool { return false }
	}
	if h.Unattended == nil {
		h.Unattended = func() bool { return false }
	}
	if h.OnTick == nil {
		h.OnTick = func() {}
	}
	return h
}

// runAgentEffect is stream_completion's Go folding: one streaming call, all
// failures become llm.failed — the effect table never throws failures back
// at the loop, because "retry or give up" is the reducer's call. Only a
// dispatch-side budget error propagates.
func runAgentEffect(ctx context.Context, cfg KernelConfig, hooks provider.ProviderHooks, snap state.AgentState, d *Dispatch) error {
	// Resolve first (MoonBit run_agent_effect: a resolve error is
	// llm.failed(kind=model) BEFORE llm.started — the stream never opens).
	client, err := cfg.clientFor(snap)
	if err != nil {
		kind := common.KindModel
		return d.Send(action.LlmFailedAction{Data: action.LlmFailedData{
			Error: err.Error(),
			Kind:  kind,
		}})
	}
	if err := d.Send(action.LlmStartedAction{}); err != nil {
		return err
	}
	opts := cfg.Options
	// The current attempt number (attempt N of M): the kernel counts retries
	// (llm_attempts, starting at 1); the effect reads, never writes.
	opts.Attempt = snap.LlmAttempts
	if opts.Attempt < 1 {
		opts.Attempt = 1
	}
	opts.MaxAttempts = snap.MaxLlmAttempts
	if opts.MaxAttempts < 1 {
		opts.MaxAttempts = 2
	}
	// The thinking level follows the state's current model (MoonBit resolves
	// with thinking=state.model.thinking_level each call).
	opts.ThinkingLevel = snap.Model.ThinkingLevel
	req := &provider.ChatRequest{
		System:   snap.Prompt.SystemPrompt,
		Messages: chatMessagesFromKernel(snap.Messages),
		Tools:    toolsFromKernel(snap.Prompt.Tools),
	}
	// The request-assembly seam: plugins rewrite the assembled request here;
	// nil leaves it exactly as the state assembles it.
	if cfg.AssembleRequest != nil {
		cfg.AssembleRequest(snap, req)
	}
	// The abort source is the driver's aborted mirror OR'd with the caller's
	// predicate (the web/session layer may have its own switch in phase 5).
	shouldAbort := func() bool {
		if hooks.ShouldAbort() {
			return true
		}
		return d.agent.Aborted()
	}
	onContent := func(text string) {
		hooks.OnContent(text)
		_ = d.Send(action.LlmDeltaAction{Delta: text})
	}
	onThinking := func(text string) {
		hooks.OnThinking(text)
		_ = d.Send(action.LlmThinkingAction{Delta: text})
	}
	outcome := provider.RunChat(ctx, client, req, opts, provider.ProviderHooks{
		OnContent:   onContent,
		OnThinking:  onThinking,
		ShouldAbort: shouldAbort,
		Unattended:  hooks.Unattended,
		OnTick:      hooks.OnTick,
	})
	if outcome.Failure != nil {
		f := outcome.Failure
		var cause *common.StopCause
		if c, ok := stopCauseFromString(f.Cause); ok {
			cause = &c
		}
		return d.Send(action.LlmFailedAction{Data: action.LlmFailedData{
			Error: f.Error,
			Kind:  common.LlmErrorKind(f.Kind),
			Cause: cause,
		}})
	}
	return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
		Message: assistantPartFromProvider(outcome.Message),
	}})
}

// runToolsEffect is run_tools_with_hooks' orchestration (the executor is
// injected; the real tools land in phase 3). Sequential, one result per
// call, batch done at the end.
//
// The enablement check is kernel-owned (review F1; effect.mbt:1033-1116):
// a name not declared to the model (state.prompt.tools) returns 未知工具 no
// matter who claims it — the declaration surface is the execution surface,
// and a route / executor can never widen it.
func runToolsEffect(ctx context.Context, cfg KernelConfig, hooks provider.ProviderHooks, snap state.AgentState, calls []message.ToolCall, d *Dispatch) error {
	enabled := make(map[string]bool, len(snap.Prompt.Tools))
	for _, definition := range snap.Prompt.Tools {
		enabled[definition.Name] = true
	}
	index := 0
	for index < len(calls) {
		hooks.OnTick()
		call := calls[index]
		// The tool-batch interruption point: the RUNNING call is not cut
		// (the process is up; a hard stop would leave half-written files) —
		// from the next one on, failure results are synthesized and shop
		// closes. Every toolCall must have a result, or the next request is
		// an illegal message sequence.
		if abortedNow(d, hooks) {
			if err := synthSkippedResults(calls, index, cfg.Now(), d); err != nil {
				return err
			}
			return sendAbortFailure(d)
		}
		if err := d.Send(action.ToolStartAction{Call: call}); err != nil {
			return err
		}
		var outcome ToolOutcome
		if runner := cfg.resolveTool(call.Name); runner != nil && enabled[call.Name] {
			progress := func(blocks []message.Content) {
				_ = d.Send(action.ToolProgressAction{Data: action.ToolProgressData{
					ToolCallID: call.ID,
					Content:    blocks,
				}})
			}
			outcome = runner(ctx, call, progress)
		} else {
			// Unclaimed by any route, or claimed but never declared to the
			// model: the hard call only gets 未知工具 (effect.mbt:1114-1116,
			// pi's getTool() alignment).
			outcome = ToolOutcome{
				Content: []message.Content{message.TextContent("未知工具：" + call.Name)},
				IsError: true,
			}
		}
		if err := d.Send(action.ToolResultAction{Result: message.ToolResultPart{
			ToolCallID: call.ID,
			ToolName:   call.Name,
			Content:    outcome.Content,
			IsError:    outcome.IsError,
			Timestamp:  cfg.Now(),
		}}); err != nil {
			return err
		}
		index++
		// The RUNNING call was cut off by the interruption (should_abort went
		// true mid-execution): the kill's result was already dispatched (with
		// "用户中断"), and from here on the remaining calls get failure
		// results before closing shop — same shape as between-batch aborts.
		if abortedNow(d, hooks) {
			if err := synthSkippedResults(calls, index, cfg.Now(), d); err != nil {
				return err
			}
			return sendAbortFailure(d)
		}
	}
	return d.Send(action.ToolBatchDoneAction{Count: len(calls)})
}

func abortedNow(d *Dispatch, hooks provider.ProviderHooks) bool {
	if hooks.ShouldAbort() {
		return true
	}
	return d.agent.Aborted()
}

// synthSkippedResults fills "用户中断，未执行" failure results for calls from
// index on.
func synthSkippedResults(calls []message.ToolCall, index int, now int64, d *Dispatch) error {
	for i := index; i < len(calls); i++ {
		skipped := calls[i]
		if err := d.Send(action.ToolResultAction{Result: message.ToolResultPart{
			ToolCallID: skipped.ID,
			ToolName:   skipped.Name,
			Content:    []message.Content{message.TextContent("用户中断，未执行")},
			IsError:    true,
			Timestamp:  now,
		}}); err != nil {
			return err
		}
	}
	return nil

}

// sendAbortFailure is the user-interrupt llm.failed. Aborted is not
// retryable, so it always ends the turn.
func sendAbortFailure(d *Dispatch) error {
	cause := common.CauseUser
	return d.Send(action.LlmFailedAction{Data: action.LlmFailedData{
		Error: "用户中断",
		Kind:  common.KindAborted,
		Cause: &cause,
	}})
}

func stopCauseFromString(s string) (common.StopCause, bool) {
	switch s {
	case "user":
		return common.CauseUser, true
	case "timeout":
		return common.CauseTimeout, true
	case "network":
		return common.CauseNetwork, true
	default:
		return common.CauseLlmError, false
	}
}

// chatMessagesFromKernel maps the kernel history onto the provider's frozen
// chat-message shape (one-to-one with core/message's wire-relevant fields).
func chatMessagesFromKernel(messages []message.Message) []provider.ChatMessage {
	out := make([]provider.ChatMessage, 0, len(messages))
	for _, m := range messages {
		switch m.Kind {
		case message.KindUser:
			out = append(out, provider.UserMessage(blocksFromKernel(m.User.Content)...))
		case message.KindAssistant:
			out = append(out, provider.AssistantMsg(blocksFromKernel(m.Assistant.Content)...))
		case message.KindToolResult:
			text := ""
			for i, block := range m.Result.Content {
				if i > 0 {
					text += "\n"
				}
				if block.Kind == message.ContentText {
					text += block.Text
				}
			}
			out = append(out, provider.ToolResultMsg(provider.ToolResult{
				ToolCallID: m.Result.ToolCallID,
				ToolName:   m.Result.ToolName,
				Content:    text,
				IsError:    m.Result.IsError,
			}))
		case message.KindSystem:
			out = append(out, provider.SystemMsg(provider.TextBlock(m.System.Content)))
		}
	}
	return out
}

func blocksFromKernel(blocks []message.Content) []provider.Block {
	out := make([]provider.Block, 0, len(blocks))
	for _, b := range blocks {
		switch b.Kind {
		case message.ContentText:
			out = append(out, provider.TextBlock(b.Text))
		case message.ContentThinking:
			out = append(out, provider.ThinkingBlock(b.Text))
		case message.ContentToolCall:
			out = append(out, provider.ToolCallBlock(provider.ToolCall{
				ID:        b.Call.ID,
				Name:      b.Call.Name,
				Arguments: b.Call.Arguments,
			}))
		case message.ContentImage:
			out = append(out, provider.ImageBlock(b.Image))
		}
	}
	return out
}

func toolsFromKernel(tools []action.PromptToolDefinition) []provider.PromptToolDefinition {
	out := make([]provider.PromptToolDefinition, 0, len(tools))
	for _, t := range tools {
		out = append(out, provider.PromptToolDefinition{
			Name:        t.Name,
			Description: t.Description,
			Parameters:  t.Parameters,
		})
	}
	return out
}

// assistantPartFromProvider maps the provider's completed message onto the
// kernel's assistant part (blocks in emission order, stop reason, six-field
// usage).
func assistantPartFromProvider(m *provider.AssistantMessage) message.AssistantPart {
	part := message.AssistantPart{
		StopReason: m.StopReason,
		Usage:      usageFromProvider(m.Usage),
	}
	for _, b := range m.Blocks {
		switch b.Kind {
		case provider.BlockText:
			part.Content = append(part.Content, message.TextContent(b.Text))
		case provider.BlockThinking:
			part.Content = append(part.Content, message.ThinkingContent(b.Text))
		case provider.BlockToolCall:
			part.Content = append(part.Content, message.ToolCallContent(message.ToolCall{
				ID:        b.Call.ID,
				Name:      b.Call.Name,
				Arguments: b.Call.Arguments,
			}))
		case provider.BlockImage:
			part.Content = append(part.Content, message.ImageContent(b.URL))
		}
	}
	return part
}

func usageFromProvider(u provider.Usage) *message.Usage {
	return &message.Usage{
		Input:         u.Input,
		CacheRead:     u.CacheRead,
		CacheCreation: u.CacheCreation,
		Output:        u.Output,
		Reasoning:     u.Reasoning,
		Total:         u.Total,
		Cost:          u.Cost,
	}
}
