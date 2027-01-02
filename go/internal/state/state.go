// Package state ports core/state: kernel state.
//
// One rule: state only changes via actions. The reducer is a pure function,
// so every field must be recomputable from "action sequence + initial state" —
// no clock reads, no environment reads. Time and randomness are injected by
// the caller (InitialStateOptions and the reduce entry take now explicitly).
//
// Persistence discipline: transitions never mutate a received state's slices
// or maps in place — every change clones first, so old states stay valid
// snapshots (the model checker and effect snapshots rely on it; MoonBit gets
// this for free from persistent arrays).
//
// MoonBit spec: core/state/state.mbt (frozen baseline).
package state

import (
	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/compact"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

// QueuedInput is queued user input. The text is queued, not a Message:
// attachments fold into content blocks at load time, and the message is
// assembled only when actually delivered (QueueDelivered's transition).
type QueuedInput struct {
	Text    string
	Content []message.Content
	// At is the enqueue time (ms). The UI shows "queued for how long" from
	// it, and it is the FIFO's stable ordering key.
	At int64
}

// ExecutingTool is one currently running tool.
type ExecutingTool struct {
	Call      message.ToolCall
	StartedAt int64
}

// ToolProgress is a running tool's current intermediate output. It never
// enters messages early: that history is what goes to the model and only
// final values belong there — an intermediate would leave a result-less tool
// call behind after Ctrl-C (protocol-illegal) and get persisted too.
// Intermediates live here (display only); final values go to messages.
type ToolProgress struct {
	ToolCallID string
	Content    []message.Content
}

// UiPicker is an open picker (model / thinking / session).
type UiPicker struct {
	Kind     action.UiPickerKind
	Title    string
	Items    []action.UiPickerItem
	Selected int
}

// UiState is the interface's display state. It lives in state because
// rendering is a pure function of state (render(state)) — which page, scroll
// position, open picker must all be recomputable. It never persists: UI
// events only touch this block, the tree gains no nodes, and the persister
// writes nothing.
type UiState struct {
	Page        action.UiPane
	Expanded    bool
	ChatScroll  int
	TraceScroll int
	Picker      *UiPicker
}

// DefaultUiState is the fresh UI state.
func DefaultUiState() UiState {
	return UiState{Page: action.UiChat}
}

// CompactionRecord is the most recent compaction's result (the UI shows "N
// → M entries"). It is in state rather than letting the UI diff
// messages.length because that diff is meaningless after restoring history
// (that history was never compacted).
type CompactionRecord struct {
	Reason          compact.CompactReason
	SummarizedCount int
	KeptCount       int
	TokensBefore    int
	// Usage of the summary call itself, for the persister's compact record
	// (replay adds it to the session total).
	Usage *message.Usage
}

// PromptState is the prompt-side state — loaded separately from the model:
// "what we tell the model" vs "which model tells it".
type PromptState struct {
	// SystemPrompt is the base system prompt (fully rendered).
	SystemPrompt string
	// Tools is the CURRENT executable tool definitions (what actually enters
	// the LLM request). tools.changed can swap it mid-session; the execution
	// side's enablement check reads exactly this.
	Tools []action.PromptToolDefinition
	// HeadTools is the batch loaded at head time — prompt head's toolsAdded
	// uses it and is never updated.
	//
	// Why keep an "old" copy: the head is immutable history (prefix caching
	// depends on it not moving one byte). If the head followed the tool set,
	// the prefix would invalidate instantly.
	HeadTools    []action.PromptToolDefinition
	HasHeadTools bool
	// DeclaredTools is what has ALREADY been declared to the model (the
	// transcript's present state). tools.changed only updates tools; after
	// the next AgentRun appends the delta as one system message, this
	// follows — so the same delta never re-sends every round.
	DeclaredTools []action.PromptToolDefinition
	// Seeded: has the prompt been loaded (replay checks the init section).
	Seeded bool
}

// ModelState is the model-side state, loaded by ModelInit.
type ModelState struct {
	Provider string
	ModelID  string
	// ThinkingLevel: current level; "off" = no reasoning.
	ThinkingLevel string
	// Reasoning: does the model support reasoning (header display).
	Reasoning    bool
	Capabilities action.ModelCapabilities
	// ContextWindow in tokens; 0 = unknown (header hides the percentage).
	ContextWindow int
	Seeded        bool
}

// AgentState is the kernel state (~60 fields, direct translation).
type AgentState struct {
	Phase common.Phase
	// ── session identity ──
	SessionID string
	Cwd       string
	// SessionPath: this session's file (source of truth under sessions/).
	// Empty = no persistence. Injected as PI_MOON_SESSION during tool
	// execution so the model can session get/patch itself.
	SessionPath string
	// ── prompt / model ──
	Prompt PromptState
	Model  ModelState
	// Flat aliases of the frequently used prompt / model fields; the truth
	// lives in the two blocks.
	SystemPrompt  string
	ProviderName  string
	ModelID       string
	ThinkingLevel string
	// ── conversation ──
	// Messages (user / assistant / toolResult / system): the LLM's next input.
	Messages []message.Message
	// ToolNames: registered tool names (display).
	ToolNames []string
	// StreamingText: this round's accumulating assistant text.
	StreamingText string
	// ThinkingText: this round's accumulating thinking text.
	ThinkingText string
	// StreamSeq: +1 per LLM attempt start; the UI spots "another call began".
	StreamSeq        int
	PendingToolCalls []message.ToolCall
	Executing        []ExecutingTool
	// Turns: LLM rounds completed within the current turn (zeroed on
	// UserMessage).
	Turns int
	// MaxTurns: per-turn LLM call cap; nil = unlimited.
	//
	// Default unlimited: one question is one ReAct loop; the model decides
	// how many rounds it needs. Small values like 25 manifest as "the model
	// stopped mid-work" while the user sent one message.
	MaxTurns *int
	// TurnIndex: current turn number, from 1; 0 = not in a turn.
	TurnIndex int
	// StepIndex: current step number within the turn, from 1; 0 = not in one.
	StepIndex int
	// TotalSteps: completed steps of the whole session (never resets).
	TotalSteps int
	// ── queues ──
	SteerQueue    []QueuedInput
	FollowUpQueue []QueuedInput
	// DeliveringInput: queue head already "decided to send" but not yet
	// assembled into a message (in-flight).
	DeliveringInput *QueuedInput
	DeliveringAs    *common.QueueKind
	// ── compaction ──
	// Compacting: a compaction is running (the summary costs a network call,
	// possibly seconds). The UI blocks new messages during it (otherwise the
	// swap would take that message down with it).
	Compacting bool
	// CompactRequested: whether THIS compact.request was accepted by the
	// transition (false = guard failed). Wiring uses it to tell "this action
	// started compaction" from "another request arrived mid-compaction" —
	// looking at compacting alone would run the effect twice.
	CompactRequested bool
	// CompactReason: this compaction's reason (node label, failure report).
	CompactReason *compact.CompactReason
	// CompactPlan: the precomputed cut; nil = nothing to compact. The effect
	// consumes it directly — never computed twice.
	CompactPlan *compact.CutPlan
	// OpenCompactNodeID: trace node of the running compaction.
	OpenCompactNodeID  string
	HasOpenCompactNode bool
	// CompactSettings: settings.json `compaction` section (or defaults).
	CompactSettings compact.Settings
	// LastCompaction: most recent compaction result.
	LastCompaction *CompactionRecord
	// CompactionEpoch: how many times messages were swapped. The persister
	// writes a compact record when it changed.
	CompactionEpoch int
	// ── usage / errors ──
	// Usage: the most recent LLM call's (last step) usage, summary calls
	// included; nil = this process never called the model yet.
	Usage *message.Usage
	// SessionUsage: all LLM calls of this session accumulated (history from
	// the session file + this process's own). Only grows; ConversationReset
	// zeroes it; session_usage cost is the session cost.
	SessionUsage message.Usage
	// Error: the most recent error text.
	Error    string
	HasError bool
	// ErrorNodeID: trace node of that error.
	ErrorNodeID        string
	HasErrorNodeID     bool
	ErrorKind          *common.LlmErrorKind
	StopReason         *common.StopReason
	StopCause          *common.StopCause
	StopCauseDetail    string
	HasStopCauseDetail bool
	// Retrying: this failure is being auto-retried (UI shows "retrying…").
	Retrying bool
	Aborted  bool
	// ── trace ──
	Trace trace.Tree
	// TraceBegun: the tree was opened (the user sent a first message).
	TraceBegun bool
	// ModelTraceDirty: model / thinking changed after the tree opened, not
	// yet written into it.
	ModelTraceDirty bool
	OpenLlmNodeID   string
	HasOpenLlmNode  bool
	OpenStepNodeID  string
	HasOpenStepNode bool
	OpenTurnNodeID  string
	HasOpenTurnNode bool
	// OpenTurnSeq is OpenTurnNodeID's number: tells "container open" from
	// "old container awaiting close".
	OpenTurnSeq    int
	HasOpenTurnSeq bool
	// TurnSteps: steps already finished within the current turn (turn.end
	// label).
	TurnSteps int
	// StepToolCalls: tools already finished within the current step
	// (step.end label).
	StepToolCalls   int
	OpenToolNodeIDs map[string]string
	ToolProgress    map[string]ToolProgress
	// ToolTimings: completed tools' durations (ms), keyed by tool_call_id.
	ToolTimings map[string]int64
	// ── UI (changed only by UI events; never traced, never persisted) ──
	Ui UiState
	// ── budget / timeout / persistence ──
	// LlmAttempts: LLM attempts made this turn (since UserMessage).
	LlmAttempts int
	// MaxLlmAttempts: max attempts per turn (first included); 2 = one retry.
	MaxLlmAttempts int
	// LlmTimeoutMs: one LLM call's idle timeout (ms): this long without a
	// stream event kills it.
	LlmTimeoutMs int64
	// PersistedSeq: node-count cursor already persisted.
	PersistedSeq int
}

// DefaultLlmTimeoutMs: idle semantics, not total duration — the budget is
// "how long without data"; a long generation is never limited (upstream pi's
// undici bodyTimeout shares the semantics). A total-duration gate would turn
// any request whose generation happens to exceed the threshold into a
// deadlock loop.
const DefaultLlmTimeoutMs = 120000

// InitialStateOptions seeds CreateInitialState.
type InitialStateOptions struct {
	SystemPrompt  string
	ProviderName  string
	ModelID       string
	ThinkingLevel string
	ToolNames     []string
	// MaxTurns nil = unlimited.
	MaxTurns       *int
	MaxLlmAttempts int
	LlmTimeoutMs   int64
	SessionID      string
	Cwd            string
	// SessionPath: this session's file (PI_MOON_SESSION injection).
	// Empty = no persistence.
	SessionPath string
	// Trace injects an existing tree (JSONL replay).
	Trace *trace.Tree
}

// DefaultOptions fills the defaults: thinking off, no turn cap, 2 LLM
// attempts, 120s idle budget.
func DefaultOptions(sessionID, cwd string) InitialStateOptions {
	return InitialStateOptions{
		ThinkingLevel:  "off",
		MaxLlmAttempts: 2,
		LlmTimeoutMs:   DefaultLlmTimeoutMs,
		SessionID:      sessionID,
		Cwd:            cwd,
	}
}

// CreateInitialState builds the fresh state.
func CreateInitialState(options InitialStateOptions) AgentState {
	prompt := PromptState{
		SystemPrompt: options.SystemPrompt,
		Seeded:       false,
	}
	model := ModelState{
		Provider:      options.ProviderName,
		ModelID:       options.ModelID,
		ThinkingLevel: options.ThinkingLevel,
		// Pre-load we don't know: conservatively unsupported. ModelInit fills
		// the truth in.
		Reasoning:    false,
		Capabilities: action.NoCapabilities,
	}
	traceTree := trace.NewTree(options.SessionID)
	if options.Trace != nil {
		traceTree = *options.Trace
	}
	names := append([]string(nil), options.ToolNames...)
	return AgentState{
		Phase:           common.PhaseIdle,
		SessionID:       options.SessionID,
		Cwd:             options.Cwd,
		SessionPath:     options.SessionPath,
		Prompt:          prompt,
		Model:           model,
		SystemPrompt:    options.SystemPrompt,
		ProviderName:    options.ProviderName,
		ModelID:         options.ModelID,
		ThinkingLevel:   options.ThinkingLevel,
		ToolNames:       names,
		SessionUsage:    message.ZeroUsage(),
		CompactSettings: compact.DefaultSettings(),
		Trace:           traceTree,
		Ui:              DefaultUiState(),
		OpenToolNodeIDs: map[string]string{},
		ToolProgress:    map[string]ToolProgress{},
		ToolTimings:     map[string]int64{},
		MaxTurns:        options.MaxTurns,
		MaxLlmAttempts:  options.MaxLlmAttempts,
		LlmTimeoutMs:    options.LlmTimeoutMs,
	}
}

// Clone returns a deep-enough copy for use as an isolated snapshot (effect
// launch / external readers): slices and maps copied, message payloads
// shared (they are treated as immutable everywhere).
func (s AgentState) Clone() AgentState {
	c := s
	c.Messages = append([]message.Message(nil), s.Messages...)
	c.ToolNames = append([]string(nil), s.ToolNames...)
	c.PendingToolCalls = append([]message.ToolCall(nil), s.PendingToolCalls...)
	c.Executing = append([]ExecutingTool(nil), s.Executing...)
	c.SteerQueue = append([]QueuedInput(nil), s.SteerQueue...)
	c.FollowUpQueue = append([]QueuedInput(nil), s.FollowUpQueue...)
	if s.DeliveringInput != nil {
		d := *s.DeliveringInput
		c.DeliveringInput = &d
	}
	c.Prompt.Tools = append([]action.PromptToolDefinition(nil), s.Prompt.Tools...)
	c.Prompt.HeadTools = append([]action.PromptToolDefinition(nil), s.Prompt.HeadTools...)
	c.Prompt.DeclaredTools = append([]action.PromptToolDefinition(nil), s.Prompt.DeclaredTools...)
	c.Model.Capabilities = s.Model.Capabilities
	c.OpenToolNodeIDs = cloneStringMap(s.OpenToolNodeIDs)
	c.ToolProgress = make(map[string]ToolProgress, len(s.ToolProgress))
	for k, v := range s.ToolProgress {
		c.ToolProgress[k] = v
	}
	c.ToolTimings = make(map[string]int64, len(s.ToolTimings))
	for k, v := range s.ToolTimings {
		c.ToolTimings[k] = v
	}
	c.Trace = s.Trace.CloneShallow()
	if s.MaxTurns != nil {
		v := *s.MaxTurns
		c.MaxTurns = &v
	}
	if s.ErrorKind != nil {
		v := *s.ErrorKind
		c.ErrorKind = &v
	}
	if s.StopReason != nil {
		v := *s.StopReason
		c.StopReason = &v
	}
	if s.StopCause != nil {
		v := *s.StopCause
		c.StopCause = &v
	}
	if s.CompactReason != nil {
		v := *s.CompactReason
		c.CompactReason = &v
	}
	if s.CompactPlan != nil {
		plan := *s.CompactPlan
		plan.Summarized = append([]message.Message(nil), plan.Summarized...)
		plan.TurnPrefix = append([]message.Message(nil), plan.TurnPrefix...)
		plan.Kept = append([]message.Message(nil), plan.Kept...)
		c.CompactPlan = &plan
	}
	if s.LastCompaction != nil {
		v := *s.LastCompaction
		c.LastCompaction = &v
	}
	if s.Usage != nil {
		v := *s.Usage
		c.Usage = &v
	}
	if s.Ui.Picker != nil {
		v := *s.Ui.Picker
		v.Items = append([]action.UiPickerItem(nil), v.Items...)
		c.Ui.Picker = &v
	}
	return c
}

func cloneStringMap(m map[string]string) map[string]string {
	out := make(map[string]string, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}
