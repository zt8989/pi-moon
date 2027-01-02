// Package action ports core/action: everything is an Action.
//
// The agent is not a first-class citizen: it is just the AgentRun action,
// exactly level with ToolCall, UserMessage and LlmDone. The reducer has no
// "if kind == agent" branch anywhere — who executes AgentRun (call the
// provider, or something else entirely) is wiring's business, decided by the
// runtime's injected effect table.
//
// The loop, written out as action names, is the whole story:
//
//	UserMessage → AgentRun → LlmStarted → LlmDelta* → LlmDone
//	                                       ├─ no tools ─────────────→ (idle)
//	                                       └─ tools → ToolCall → ToolStart*
//	                                          → ToolResult* → ToolBatchDone → AgentRun
//
// Failure and retry live in the loop too:
//
//	LlmFailed (retryable, budget left) → phase stays thinking → AgentRun
//	                                   (retry inside the same step container)
//
// MoonBit spec: core/action/action.mbt (frozen baseline). The enum becomes an
// interface + type switch (plan §3.1 phase 2).
package action

import (
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/compact"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

// AgentAction is one thing that happened (or is requested). Every variant
// carries a Name matching core/action's name table.
type AgentAction interface {
	isAction()
	Name() string
}

// PromptToolDefinition is a tool's full definition — it lands in state so
// replay never re-derives it. Only three fields: exactly what enters the LLM
// request. Parameters is a JSON-schema string, passed to the provider as-is.
type PromptToolDefinition struct {
	Name        string
	Description string
	Parameters  string
}

// ModelCapabilities is the model-side capability flags (pi-ai Model's
// supports* fields). Only the three that actually change behavior here:
// mid-conversation system messages, mid-conversation tool additions, and the
// developer role.
type ModelCapabilities struct {
	MidConvoSystemMessages bool
	MidConvoToolAdditions  bool
	DeveloperRole          bool
}

// NoCapabilities is the conservative default.
var NoCapabilities = ModelCapabilities{}

// ModelSpec is one model-side parameter set — ModelInit and ModelChanged
// share the shape; the two actions differ only in semantics (load vs switch).
type ModelSpec struct {
	Provider      string
	ModelID       string
	ThinkingLevel string
	Reasoning     bool
	Capabilities  ModelCapabilities
	ContextWindow int
}

// PromptInitData loads the prompt: the fully assembled system prompt plus
// the tools' complete definitions.
type PromptInitData struct {
	SystemPrompt string
	Tools        []PromptToolDefinition
}

// UserInput is what the user said. With attachments, content mixes text /
// image blocks.
type UserInput struct {
	Text    string
	Content []message.Content
}

// QueuedInputAction is queued input (steer / followUp). The two queues differ
// only in delivery timing.
type QueuedInputAction struct {
	Text    string
	Content []message.Content
	Kind    common.QueueKind
}

// StepEndData closes one step. It deliberately carries no derived numbers
// besides step_index: attempt is derived by the reducer from state — writing
// it here would mean two sources of truth.
type StepEndData struct {
	StepIndex int
	Status    string // trace node status name: "ok" / "error" / "aborted"
	ToolCalls int
}

// LlmDoneData is one completed LLM call.
type LlmDoneData struct {
	Message message.AssistantPart
	// NodeID is the trace node id of this attempt, when the effect knows it.
	NodeID    string
	HasNodeID bool
}

// LlmFailedData is one failed LLM call. Kind decides retry; Cause is the
// concrete reason for the UI.
type LlmFailedData struct {
	Error     string
	Kind      common.LlmErrorKind
	NodeID    string
	HasNodeID bool
	Cause     *common.StopCause
}

// ToolProgressData is a streaming increment of a running tool. Content is
// "everything so far", not a diff — the UI replaces wholesale. The final
// value reaches messages via ToolResult; this is intermediate, display-only.
type ToolProgressData struct {
	ToolCallID string
	Content    []message.Content
}

// SessionRestoredData restores a persisted session in one action: prompt /
// model load + messages + trace + persistence cursor, written into state
// atomically.
//
// Why not prompt.init + one user.message per entry: that would replay the
// history through the trace tree (duplicate nodes, misplaced tip), and
// begin_trace would attach the load nodes at the wrong place.
type SessionRestoredData struct {
	// Prompt: system prompt + the tools loaded at head time.
	Prompt PromptInitData
	// Tools is the CURRENT tool set (differs from prompt.tools when
	// tools.changed fired mid-session).
	Tools    []PromptToolDefinition
	Model    ModelSpec
	Messages []message.Message
	// Trace comes in restored form; the reducer recomputes its tip.
	Trace        trace.Tree
	PersistedSeq int
	// Usage is the accumulated usage of every LLM call in the session file
	// (computed on replay; the web budget view reads the live state).
	Usage message.Usage
}

// ConversationResetData clears the conversation (optionally switching to a
// new session id).
type ConversationResetData struct {
	// SessionID nil = keep the current one.
	SessionID    string
	HasSessionID bool
	// SessionPath: the new session file path; nil = keep the old one. The
	// web UI's "＋ new session" must pass one: reusing the old path leaks the
	// old conversation into the new session file (double header) and
	// PI_MOON_SESSION still points at the old file.
	SessionPath    string
	HasSessionPath bool
}

// CompactDoneData: compaction finished — messages is the ENTIRE new history
// (summary + kept tail), not a delta. Compaction's essence is "replace a
// middle span"; a delta cannot express that.
type CompactDoneData struct {
	Messages []message.Message
	// Summary is the summary text (UI / trace can expand it).
	Summary string
	// TokensBefore is the estimated token count before compaction.
	TokensBefore int
	// SummarizedCount / KeptCount: messages summarized away / kept.
	// SummarizedCount == 0 means there was nothing to compact.
	SummarizedCount int
	KeptCount       int
	// Usage is what the summary call itself cost.
	Usage *message.Usage
}

// CompactFailedData: compaction failed. The conversation stays untouched
// (compaction is an optimization, not a correctness requirement).
type CompactFailedData struct {
	Error string
}

// AgentAction variants — one struct per MoonBit enum variant.
type (
	PromptInitAction      struct{ Data PromptInitData }
	ModelInitAction       struct{ Spec ModelSpec }
	ModelChangedAction    struct{ Spec ModelSpec }
	ThinkingChangedAction struct{ Level string }
	// UserMessageAction is what the user said; ignored (not queued) unless
	// the phase guard routes it to the steer queue.
	UserMessageAction struct{ Input UserInput }
	// QueueInputAction is in-flight user input: idle converts it directly
	// into a user message, otherwise it queues.
	QueueInputAction struct{ Input QueuedInputAction }
	// QueueDeliveredAction: one queued input has been taken out and assembled
	// into a user message.
	QueueDeliveredAction struct{ Input QueuedInputAction }
	// QueueClearAction clears both queues (no more delivery). Each queued
	// input leaves an Aborted trace node (full text in detail), not in
	// messages — cleared input leaves a mark but never reaches the model.
	QueueClearAction struct{}
	// TurnStartAction opens one user-input-initiated turn.
	TurnStartAction struct{}
	TurnEndAction   struct{}
	// TurnContinueAction resumes the current turn (/continue): no user
	// message inserted, a new turn opens directly.
	TurnContinueAction struct{}
	// AbortRequestAction is the kernel-visible cancel event (Esc / Ctrl+C).
	// The effect side's should_abort closure does the actual cutting (network
	// / process kill); this action lets the reducer also KNOW the user hit
	// stop — so tool.batch.done sees aborted and closes the turn instead of
	// starting another LLM call. Without it, "batch finished normally + user
	// already pressed Esc" could only stop via a synthetic llm.failed, and
	// the kernel would be blind to cancellation throughout.
	AbortRequestAction struct{}
	// StepStartAction: one LLM call plus the tool batch it triggers.
	StepStartAction struct{}
	StepEndAction   struct{ Data StepEndData }
	// AgentRunAction runs one round of dialogue (= one LLM call). Who
	// executes it is the effect table's business.
	AgentRunAction struct {
		Text    string
		HasText bool
	}
	LlmStartedAction  struct{}
	LlmDeltaAction    struct{ Delta string }
	LlmThinkingAction struct{ Delta string }
	LlmDoneAction     struct{ Data LlmDoneData }
	LlmFailedAction   struct{ Data LlmFailedData }
	// LlmGiveupAction: retries exhausted or not retryable — done for good,
	// phase back to idle.
	LlmGiveupAction struct{ Data LlmFailedData }
	// ToolCallAction: these tool calls need execution.
	ToolCallAction struct{ Calls []message.ToolCall }
	// ToolStartAction: one tool began executing.
	ToolStartAction    struct{ Call message.ToolCall }
	ToolProgressAction struct{ Data ToolProgressData }
	// ToolResultAction: one tool produced its result.
	ToolResultAction struct{ Result message.ToolResultPart }
	// ToolBatchDoneAction: a batch of tools finished.
	ToolBatchDoneAction struct{ Count int }
	// SessionPersistedAction: trace nodes persisted (cursor moves back up).
	SessionPersistedAction struct{ UpToSeq int }
	// ToolsChangedAction: the current tool set changed. Only updates the
	// current declaration; the delta becomes one system message appended by
	// the next AgentRun.
	ToolsChangedAction      struct{ Tools []PromptToolDefinition }
	SessionRestoredAction   struct{ Data SessionRestoredData }
	ConversationResetAction struct{ Data ConversationResetData }
	// CompactRequestAction starts one compaction. It carries no result — the
	// effect does the real work (costs money, hits the network), results come
	// back via CompactDone / CompactFailed.
	CompactRequestAction struct{ Reason compact.CompactReason }
	CompactDoneAction    struct{ Data CompactDoneData }
	CompactFailedAction  struct{ Data CompactFailedData }
	// CompactSettingsChangedAction updates the compaction parameters
	// (settings.json `compaction` section).
	CompactSettingsChangedAction struct{ Settings compact.Settings }
	// UiAction wraps a display-only UI event.
	UiAction struct{ Event UiEvent }
)

func (PromptInitAction) isAction()             {}
func (ModelInitAction) isAction()              {}
func (ModelChangedAction) isAction()           {}
func (ThinkingChangedAction) isAction()        {}
func (UserMessageAction) isAction()            {}
func (QueueInputAction) isAction()             {}
func (QueueDeliveredAction) isAction()         {}
func (QueueClearAction) isAction()             {}
func (TurnStartAction) isAction()              {}
func (TurnEndAction) isAction()                {}
func (TurnContinueAction) isAction()           {}
func (AbortRequestAction) isAction()           {}
func (StepStartAction) isAction()              {}
func (StepEndAction) isAction()                {}
func (AgentRunAction) isAction()               {}
func (LlmStartedAction) isAction()             {}
func (LlmDeltaAction) isAction()               {}
func (LlmThinkingAction) isAction()            {}
func (LlmDoneAction) isAction()                {}
func (LlmFailedAction) isAction()              {}
func (LlmGiveupAction) isAction()              {}
func (ToolCallAction) isAction()               {}
func (ToolStartAction) isAction()              {}
func (ToolProgressAction) isAction()           {}
func (ToolResultAction) isAction()             {}
func (ToolBatchDoneAction) isAction()          {}
func (SessionPersistedAction) isAction()       {}
func (ToolsChangedAction) isAction()           {}
func (SessionRestoredAction) isAction()        {}
func (ConversationResetAction) isAction()      {}
func (CompactRequestAction) isAction()         {}
func (CompactDoneAction) isAction()            {}
func (CompactFailedAction) isAction()          {}
func (CompactSettingsChangedAction) isAction() {}
func (UiAction) isAction()                     {}

// Name implements AgentAction (names match core/action's table).
func (PromptInitAction) Name() string             { return "prompt.init" }
func (ModelInitAction) Name() string              { return "model.init" }
func (ModelChangedAction) Name() string           { return "model.changed" }
func (ThinkingChangedAction) Name() string        { return "thinking.changed" }
func (UserMessageAction) Name() string            { return "user.message" }
func (QueueInputAction) Name() string             { return "queue.input" }
func (QueueDeliveredAction) Name() string         { return "queue.delivered" }
func (QueueClearAction) Name() string             { return "queue.clear" }
func (TurnStartAction) Name() string              { return "turn.start" }
func (TurnEndAction) Name() string                { return "turn.end" }
func (TurnContinueAction) Name() string           { return "turn.continue" }
func (AbortRequestAction) Name() string           { return "abort.request" }
func (StepStartAction) Name() string              { return "step.start" }
func (StepEndAction) Name() string                { return "step.end" }
func (AgentRunAction) Name() string               { return "agent.run" }
func (LlmStartedAction) Name() string             { return "llm.started" }
func (LlmDeltaAction) Name() string               { return "llm.delta" }
func (LlmThinkingAction) Name() string            { return "llm.thinking" }
func (LlmDoneAction) Name() string                { return "llm.done" }
func (LlmFailedAction) Name() string              { return "llm.failed" }
func (LlmGiveupAction) Name() string              { return "llm.giveup" }
func (ToolCallAction) Name() string               { return "tool.call" }
func (ToolStartAction) Name() string              { return "tool/start" }
func (ToolProgressAction) Name() string           { return "tool.progress" }
func (ToolResultAction) Name() string             { return "tool.result" }
func (ToolBatchDoneAction) Name() string          { return "tool.batch.done" }
func (SessionPersistedAction) Name() string       { return "session.persisted" }
func (ToolsChangedAction) Name() string           { return "tools.changed" }
func (SessionRestoredAction) Name() string        { return "session.restored" }
func (ConversationResetAction) Name() string      { return "conversation.reset" }
func (CompactRequestAction) Name() string         { return "compact.request" }
func (CompactDoneAction) Name() string            { return "compact.done" }
func (CompactFailedAction) Name() string          { return "compact.failed" }
func (CompactSettingsChangedAction) Name() string { return "compact.settings" }
func (a UiAction) Name() string                   { return a.Event.Name() }

// UiPickerKind: which picker is open (model / thinking level / session).
type UiPickerKind int

const (
	ModelPicker UiPickerKind = iota
	ThinkingPicker
	SessionPicker
)

// UiPickerItem is one row of a picker. Content comes from models.json / the
// session directory, computed by the UI layer and placed into the action
// wholesale when opened — the reducer never reads files.
type UiPickerItem struct {
	Label    string
	Detail   string
	Provider string
	ModelID  string
	Level    string
	// Path: the session-restore picker's file path (empty elsewhere).
	Path string
}

// UiPickerData opens one picker.
type UiPickerData struct {
	Kind  UiPickerKind
	Title string
	Items []UiPickerItem
	// Selected: initially selected row (e.g. the current model's row).
	Selected int
}

// UiPane: which page — chat or trace.
type UiPane int

const (
	UiChat UiPane = iota
	UiTrace
)

// UiEvent is one display event. Three boundaries:
//  1. It only touches state.ui — phase / messages / trace stay untouched, so
//     the trace and the session file gain nothing ("scrolled to line 40" is
//     not something that happened).
//  2. Wiring never emits a Cmd: UI events never cause effects.
//  3. Not routed through Send's external queue: DispatchUI reduces it
//     synchronously; keys work mid-generation.
type UiEvent interface {
	isUiEvent()
	Name() string
}

// UI event variants.
type (
	// PageToggledEvent (Ctrl+R): chat ↔ trace.
	PageToggledEvent struct{}
	// ExpandToggledEvent (Ctrl+O): tool output / summary expanded ↔ collapsed.
	ExpandToggledEvent struct{}
	// ScrolledEvent: relative scroll (positive = look back, negative =
	// follow, in lines).
	ScrolledEvent struct {
		Pane  UiPane
		Delta int
	}
	// ScrollHomeEvent: jump to the top.
	ScrollHomeEvent struct{ Pane UiPane }
	// ScrollEndEvent: back to bottom-follow.
	ScrollEndEvent struct{ Pane UiPane }
	// PickerOpenedEvent: open a picker (items precomputed by the UI layer).
	PickerOpenedEvent struct{ Data UiPickerData }
	// PickerClosedEvent: close the picker (Esc / Ctrl+C / confirm).
	PickerClosedEvent struct{}
	// PickerMovedEvent: move the picker selection (± delta; clamped, Home /
	// End pass huge values).
	PickerMovedEvent struct{ Delta int }
)

func (PageToggledEvent) isUiEvent()   {}
func (ExpandToggledEvent) isUiEvent() {}
func (ScrolledEvent) isUiEvent()      {}
func (ScrollHomeEvent) isUiEvent()    {}
func (ScrollEndEvent) isUiEvent()     {}
func (PickerOpenedEvent) isUiEvent()  {}
func (PickerClosedEvent) isUiEvent()  {}
func (PickerMovedEvent) isUiEvent()   {}

func (PageToggledEvent) Name() string   { return "ui.page" }
func (ExpandToggledEvent) Name() string { return "ui.expand" }
func (ScrolledEvent) Name() string      { return "ui.scroll" }
func (ScrollHomeEvent) Name() string    { return "ui.scroll.jump" }
func (ScrollEndEvent) Name() string     { return "ui.scroll.jump" }
func (PickerOpenedEvent) Name() string  { return "ui.picker.open" }
func (PickerClosedEvent) Name() string  { return "ui.picker.close" }
func (PickerMovedEvent) Name() string   { return "ui.picker.move" }
