// traceops.go ports core/loop/trace_ops.mbt: trace helpers — all pure
// functions, so the two tables below read like business logic instead of XML.
// They correspond to the reducer.ts helpers of the original project; a
// separate file keeps the "action transition table" and "state mutation
// details" readable apart.
package loop

import (
	"fmt"
	"strings"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

// TurnCounters is the new-turn counter reset bundle. The three new-turn
// entries (user.message / queue.delivered's followUp / turn.end's followUp)
// share this one — writing it three times would drift, and the symptom is
// "the second turn's counters start from 1".
type TurnCounters struct {
	Turns       int
	LlmAttempts int
	Retrying    bool
	StepIndex   int
	TurnSteps   int
}

func newTurnCounters() TurnCounters { return TurnCounters{} }

// OpenStepNode opens a new step container (one LLM call + its tool batch).
//
// Why the parent is the turn container: this is where the fork semantics
// lives. A step hangs under the TURN node (not the tip): tool results advance
// the tip (ToolResult is in the set); if steps also hung off the tip, the
// second step would land under the first step's tool.result and depth would
// be unbounded.
//
// Retries never come through here (the container stays open), so whatever
// arrives here is always a genuinely new step.
func openStepNode(s state.AgentState, now int64) (state.AgentState, trace.Node) {
	parentID := s.Trace.TipID
	if s.HasOpenTurnNode {
		parentID = s.OpenTurnNodeID
	}
	stepIndex := s.StepIndex + 1
	tree, node := trace.Append(
		s.Trace, parentID, trace.KindStepStart, trace.StatusPending,
		fmt.Sprintf("第 %d 步", stepIndex), now,
		trace.WithMeta([]trace.MetaPair{
			{Key: "provider", Value: s.ProviderName},
			{Key: "model", Value: s.ModelID},
		}),
	)
	s.Trace = tree
	s.OpenLlmNodeID = node.ID
	s.HasOpenLlmNode = true
	s.OpenStepNodeID = node.ID
	s.HasOpenStepNode = true
	s.StepIndex = stepIndex
	// Attempt counting starts at 1: the first attempt of this container.
	// LlmFailed bumps it on the SAME container — the retry budget is
	// therefore per-step.
	s.LlmAttempts = 1
	s.Retrying = false
	s.StepToolCalls = 0
	return s, node
}

// CloseLlmSuccess hangs llm.result under the step — the node that advances
// the tip.
func closeLlmSuccess(s state.AgentState, now int64, detail string, msg message.Message) state.AgentState {
	openID := ""
	if s.HasOpenStepNode {
		openID = s.OpenStepNodeID
	} else if s.HasOpenLlmNode {
		openID = s.OpenLlmNodeID
	}
	if openID != "" {
		s.Trace = trace.Patch(s.Trace, openID, trace.PatchStatus(trace.StatusOk), trace.PatchEndedAt(now))
	}
	tree, _ := trace.Append(
		s.Trace, openID, trace.KindLlmResult, trace.StatusOk,
		common.Summarize(detail), now,
		trace.WithDetail(detail),
		trace.WithMessage(msg),
		trace.WithEndedAt(now),
	)
	s.Trace = tree
	s.HasOpenLlmNode = false
	s.Retrying = false
	return s
}

// CloseStepNode closes the current step container (a step.end node). It does
// NOT advance the tip — the result inside does.
func closeStepNode(s state.AgentState, now int64, status trace.NodeStatus) state.AgentState {
	if !s.HasOpenStepNode {
		s.HasOpenLlmNode = false
		return s
	}
	openID := s.OpenStepNodeID
	// step_tool_calls is read into the label FIRST and zeroed in the return
	// value after — the order reversed means the label would read 0 forever.
	toolCalls := s.StepToolCalls
	tree, _ := trace.Append(
		s.Trace, openID, trace.KindStepEnd, status,
		fmt.Sprintf("第 %d 步结束（%d 个工具调用）", s.StepIndex, toolCalls), now,
		trace.WithMeta([]trace.MetaPair{{Key: "tools", Value: fmt.Sprintf("%d", toolCalls)}}),
		trace.WithEndedAt(now),
	)
	s.Trace = tree
	s.HasOpenStepNode = false
	s.HasOpenLlmNode = false
	s.TotalSteps++
	s.StepToolCalls = 0
	// turn_steps increments HERE, not at the call sites. Four places call
	// this; missing one undercounts a step — and turn.end's label would say
	// "1 step" while the tree plainly has two step.ends. That failure raises
	// no error; the numbers just stop matching.
	s.TurnSteps++
	return s
}

// CloseTurnNode closes the whole turn (a turn.end node — it ADVANCES the
// tip). Unlike steps, closing a turn container must advance the tip: what
// grows next (next turn, next user message) grows under it.
func closeTurnNode(s state.AgentState, now int64, reason common.TurnEndReason, reasonText string) state.AgentState {
	if !s.HasOpenTurnNode {
		return s
	}
	openID := s.OpenTurnNodeID
	status := trace.StatusErrored
	switch reason {
	case common.TurnCompleted:
		status = trace.StatusOk
	case common.TurnAborted:
		status = trace.StatusAborted
	}
	tree, _ := trace.Append(
		s.Trace, openID, trace.KindTurnEnd, status,
		fmt.Sprintf("回合 %d 结束：%s", s.TurnIndex, reasonText), now,
		trace.WithMeta([]trace.MetaPair{
			{Key: "reason", Value: reason.Name()},
			{Key: "steps", Value: fmt.Sprintf("%d", s.TurnSteps)},
		}),
		trace.WithEndedAt(now),
	)
	s.Trace = tree
	s.HasOpenTurnNode = false
	s.HasOpenTurnSeq = false
	return s
}

// CloseLlmFailure hangs an error node under the attempt.
//
// Error nodes do NOT advance the tip — so the next retry's output lands in
// the same step container, not under "the error's children are canon".
func closeLlmFailure(s state.AgentState, now int64, errMsg string, kind common.LlmErrorKind, nodeID string, hasNodeID bool, cause common.StopCause, willRetry bool) state.AgentState {
	openID := ""
	if hasNodeID {
		openID = nodeID
	} else if s.HasOpenStepNode {
		openID = s.OpenStepNodeID
	}
	status := trace.StatusErrored
	if kind == common.KindAborted {
		status = trace.StatusAborted
	}
	// The container's closing mark only fires when actually done: while
	// retrying, the container stays open — marking it would render an open
	// container as closed and freeze its duration at the first failure.
	if !willRetry && openID != "" {
		s.Trace = trace.Patch(s.Trace, openID, trace.PatchStatus(status), trace.PatchEndedAt(now))
	}
	tree, node := trace.Append(
		s.Trace, openID, trace.KindError, status,
		errMsg, now,
		trace.WithDetail(errMsg),
		trace.WithMeta([]trace.MetaPair{
			{Key: "kind", Value: kind.Name()},
			{Key: "cause", Value: cause.Name()},
		}),
		trace.WithEndedAt(now),
	)
	s.Trace = tree
	if willRetry {
		s.OpenLlmNodeID = openID
		s.HasOpenLlmNode = openID != ""
	} else {
		s.HasOpenLlmNode = false
	}
	s.ErrorNodeID = node.ID
	s.HasErrorNodeID = true
	s.ErrorKind = &kind
	return s
}

// ApplyModelSpec writes a model spec into the state's model block and the
// flat aliases.
func applyModelSpec(s state.AgentState, spec action.ModelSpec) state.AgentState {
	s.Model = state.ModelState{
		Provider:      spec.Provider,
		ModelID:       spec.ModelID,
		ThinkingLevel: spec.ThinkingLevel,
		Reasoning:     spec.Reasoning,
		Capabilities:  spec.Capabilities,
		ContextWindow: spec.ContextWindow,
		Seeded:        true,
	}
	s.ProviderName = spec.Provider
	s.ModelID = spec.ModelID
	s.ThinkingLevel = spec.ThinkingLevel
	return s
}

// AppendPromptNodes appends the prompt half (base / tools) to the tree;
// parent is the current tip. Node content reads from state, so what's
// appended is necessarily the version in effect at that moment — what the
// model actually saw. Does not advance the tip: context is not "something
// that happened".
func appendPromptNodes(tree trace.Tree, prompt state.PromptState, now int64) trace.Tree {
	tree, baseNode := trace.Append(
		tree, tree.TipID, trace.KindPromptBase, trace.StatusOk,
		common.Summarize(prompt.SystemPrompt), now,
		trace.WithDetail(prompt.SystemPrompt),
		trace.WithEndedAt(now),
	)
	toolNames := make([]string, 0, len(prompt.Tools))
	toolDetails := make([]string, 0, len(prompt.Tools))
	for _, tool := range prompt.Tools {
		toolNames = append(toolNames, tool.Name)
		toolDetails = append(toolDetails, tool.Name+": "+tool.Description)
	}
	label := "（无）"
	if len(toolNames) > 0 {
		label = strings.Join(toolNames, ", ")
	}
	// Parent is the base node's ID (not the tip — prompt.base does not
	// advance the tip; taking the tip would grab the pre-load tip and the
	// two siblings would scatter).
	next, _ := trace.Append(
		tree, baseNode.ID, trace.KindPromptTools, trace.StatusOk,
		label, now,
		trace.WithDetail(strings.Join(toolDetails, "\n")),
		trace.WithMeta([]trace.MetaPair{{Key: "count", Value: fmt.Sprintf("%d", len(prompt.Tools))}}),
		trace.WithEndedAt(now),
	)
	return next
}

// AppendModelNode appends the model half (provider / model / thinking /
// capabilities) to the tree.
func appendModelNode(tree trace.Tree, model state.ModelState, now int64, kind trace.NodeKind) trace.Tree {
	caps := model.Capabilities
	next, _ := trace.Append(
		tree, tree.TipID, kind, trace.StatusOk,
		model.Provider+"/"+model.ModelID, now,
		trace.WithMeta([]trace.MetaPair{
			{Key: "thinking", Value: model.ThinkingLevel},
			{Key: "reasoning", Value: boolString(model.Reasoning)},
			{Key: "midConvoSystem", Value: boolString(caps.MidConvoSystemMessages)},
			{Key: "midConvoTools", Value: boolString(caps.MidConvoToolAdditions)},
			{Key: "developerRole", Value: boolString(caps.DeveloperRole)},
		}),
		trace.WithEndedAt(now),
	)
	return next
}

func boolString(b bool) string {
	if b {
		return "true"
	}
	return "false"
}

// BeginTrace backfills the load-phase trace nodes — at the moment the user
// sends the first message.
//
// Loading (prompt / model) must be immediately available (the opening tool
// list, the header's model display), so it only touches state and skips the
// trace tree; leaving marks on the tree waits for actual dialogue.
//
// Idempotent: guarded by trace_begun.
func beginTrace(s state.AgentState, now int64) trace.Tree {
	if s.TraceBegun {
		return s.Trace
	}
	tree := s.Trace
	if s.Prompt.Seeded {
		tree = appendPromptNodes(tree, s.Prompt, now)
	}
	if s.Model.Seeded {
		tree = appendModelNode(tree, s.Model, now, trace.KindModelInit)
	}
	return tree
}

// FlushModelChange backfills "the model / level changed" as ONE model.changed
// node — deferred until the next message actually goes out. Not filled at
// ModelChanged / ThinkingChanged time: those are UI gestures; the trace tree
// answers "what was actually sent this round". Flip the model three times =
// ONE node on the tree.
func flushModelChange(s state.AgentState, now int64) state.AgentState {
	if !s.ModelTraceDirty {
		return s
	}
	s.Trace = appendModelNode(s.Trace, s.Model, now, trace.KindModelChanged)
	s.ModelTraceDirty = false
	return s
}

// DedupeToolCallIDs renames duplicate tool call ids so one round's ids are
// unique.
//
// The protocol wants one toolResult per toolCall of an assistant message,
// paired by id. Models occasionally return DUPLICATE ids, and then result
// dedup drops the second result (the stream becomes "2 calls, 1 result" —
// protocol-illegal).
//
// Dedup (dropping the call) is wrong — the model did ask for it. Make the id
// unique instead: a "#2", "#3" suffix per already-seen id (just a placeholder
// to the model; rewriting is safe).
func dedupeToolCallIDs(s state.AgentState, part message.AssistantPart) (message.AssistantPart, []message.ToolCall) {
	calls := part.ToolCalls()
	if len(calls) == 0 {
		return part, calls
	}
	// Already-used ids: historical toolResults + historical assistant calls.
	used := []string{}
	for _, m := range s.Messages {
		if id, ok := m.ToolResultID(); ok {
			used = append(used, id)
			continue
		}
		if m.Kind == message.KindAssistant {
			for _, call := range m.Assistant.ToolCalls() {
				used = append(used, call.ID)
			}
		}
	}
	claimed := []string{}
	rewritten := []message.ToolCall{}
	renamed := false
	for _, call := range calls {
		if !containsString(used, call.ID) && !containsString(claimed, call.ID) {
			claimed = append(claimed, call.ID)
			rewritten = append(rewritten, call)
			continue
		}
		renamed = true
		n := 2
		candidate := call.ID + "#" + fmt.Sprintf("%d", n)
		for containsString(used, candidate) || containsString(claimed, candidate) {
			n++
			candidate = call.ID + "#" + fmt.Sprintf("%d", n)
		}
		claimed = append(claimed, candidate)
		rewritten = append(rewritten, message.ToolCall{ID: candidate, Name: call.Name, Arguments: call.Arguments})
	}
	if !renamed {
		return part, rewritten
	}
	// The rewritten toolCalls must go back into content — messages need the
	// new ids, otherwise the result's id won't match the message (the exact
	// disease this prevents).
	content := make([]message.Content, 0, len(part.Content))
	index := 0
	for _, block := range part.Content {
		if block.Kind == message.ContentToolCall {
			content = append(content, message.ToolCallContent(rewritten[index]))
			index++
		} else {
			content = append(content, block)
		}
	}
	part.Content = content
	return part, rewritten
}

// WithToolDeclarations declares the tool-set delta into the message stream
// right before a request goes out.
//
// state.prompt.tools is "what can currently execute"; declared_tools is
// "what the transcript has already declared". On mismatch, one system message
// is appended (append-only — prefix caching depends on history not moving a
// byte) and the new declared set comes back. The caller writes it into
// state.prompt.declared_tools, so the same delta is not re-appended on every
// AgentRun (retries and next steps included).
func withToolDeclarations(s state.AgentState, now int64) ([]message.Message, []action.PromptToolDefinition) {
	current := s.Prompt.Tools
	declared := s.Prompt.DeclaredTools
	var added []action.PromptToolDefinition
	var updated []string
	var removed []string
	for _, tool := range current {
		if previous, ok := findTool(declared, tool.Name); ok {
			if previous != tool {
				updated = append(updated, tool.Name)
			}
			continue
		}
		added = append(added, tool)
	}
	for _, tool := range declared {
		if _, ok := findTool(current, tool.Name); !ok {
			removed = append(removed, tool.Name)
		}
	}
	if len(added) == 0 && len(updated) == 0 && len(removed) == 0 {
		return s.Messages, declared
	}
	lines := []string{"[toolset changed]"}
	var sections []message.Section
	if len(added) > 0 {
		names := make([]string, 0, len(added))
		lines = append(lines, "added:")
		for _, tool := range added {
			names = append(names, tool.Name)
			lines = append(lines, "- "+tool.Name+": "+tool.Description)
		}
		sections = append(sections, message.Section{Key: "tools_added", Value: strings.Join(names, ",")})
	}
	if len(updated) > 0 {
		lines = append(lines, "updated: "+strings.Join(updated, ","))
		sections = append(sections, message.Section{Key: "tools_updated", Value: strings.Join(updated, ",")})
	}
	if len(removed) > 0 {
		lines = append(lines, "removed: "+strings.Join(removed, ","))
		sections = append(sections, message.Section{Key: "tools_removed", Value: strings.Join(removed, ",")})
	}
	source := "tools.changed"
	sysMsg := message.SystemMsg(&message.SystemPart{
		Role:      "system",
		Content:   strings.Join(lines, "\n"),
		Sections:  sections,
		Source:    source,
		HasSource: true,
		Timestamp: now,
	})
	messages := append(append([]message.Message(nil), s.Messages...), sysMsg)
	return messages, current
}

func findTool(tools []action.PromptToolDefinition, name string) (action.PromptToolDefinition, bool) {
	for _, tool := range tools {
		if tool.Name == name {
			return tool, true
		}
	}
	return action.PromptToolDefinition{}, false
}

func containsString(list []string, v string) bool {
	for _, item := range list {
		if item == v {
			return true
		}
	}
	return false
}

// RepairTailToolCalls completes the "stopped mid-tool-call" moment before a
// resume.
//
// When the process was killed by an external timeout, the last message is
// likely an assistant with a toolCall (its result never arrived) — an
// ILLEGAL shape: providers require a toolResult right after every toolCall.
// Without the repair, the /continue request gets rejected.
//
// Appends only at the tail, never inserts mid-history: the session writer's
// cursor is "entries written", and an insertion would make it rewrite the
// tail entries. nil return = nothing to repair.
func repairTailToolCalls(messages []message.Message, now int64) []message.Message {
	index := len(messages) - 1
	answered := []string{}
	for index >= 0 {
		m := messages[index]
		if id, ok := m.ToolResultID(); ok {
			answered = append(answered, id)
			index--
			continue
		}
		break
	}
	if index < 0 {
		return nil
	}
	m := messages[index]
	if m.Kind != message.KindAssistant {
		return nil
	}
	var missing []message.ToolCall
	for _, call := range m.Assistant.ToolCalls() {
		if !containsString(answered, call.ID) {
			missing = append(missing, call)
		}
	}
	if len(missing) == 0 {
		return nil
	}
	repaired := append([]message.Message(nil), messages...)
	for _, call := range missing {
		repaired = append(repaired, message.ToolResultMsg(&message.ToolResultPart{
			ToolCallID: call.ID,
			ToolName:   call.Name,
			Content: []message.Content{message.TextContent(
				"（上次运行在这里被中断，工具没有返回结果）",
			)},
			IsError:   true,
			Timestamp: now,
		}))
	}
	return repaired
}
