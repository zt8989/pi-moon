// transition_helpers.go ports the remaining handlers of
// core/loop/transition.mbt (user message / UI / streaming completion / tool
// result / batch close / restore / compaction) plus the orphan-call resolver.
package loop

import (
	"fmt"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/compact"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

// transitionUserMessage: the user actually said something — backfill load
// nodes, backfill model changes, open the user node, zero the counters.
//
// Shared by UserMessage and QueueInput (idle case) — writing it twice would
// drift, and the drift makes "the second turn's counters start from 1".
func transitionUserMessage(s state.AgentState, input action.UserInput, now int64) state.AgentState {
	if s.Phase != common.PhaseIdle {
		return s
	}
	// No new lines during compaction: compaction swaps messages wholesale;
	// a line that slipped in first would be swapped away with the summary.
	if s.Compacting {
		return s
	}
	content := input.Content
	if len(content) == 0 {
		content = []message.Content{message.TextContent(input.Text)}
	}
	msg := message.UserMsg(&message.UserPart{Content: content, Timestamp: now})
	// The order is their tree order: load nodes → the model-change entry →
	// the user node.
	begun := beginTrace(s, now)
	s.Trace = begun
	withModel := flushModelChange(s, now)
	tree, _ := trace.Append(
		withModel.Trace, withModel.Trace.TipID, trace.KindUser, trace.StatusOk,
		common.Summarize(input.Text), now,
		trace.WithDetail(input.Text),
		trace.WithMessage(msg),
		trace.WithEndedAt(now),
	)
	counters := newTurnCounters()
	withModel.Trace = tree
	withModel.TraceBegun = true
	withModel.Phase = common.PhaseThinking
	withModel.HasError = false
	withModel.Error = ""
	withModel.HasErrorNodeID = false
	withModel.ErrorNodeID = ""
	withModel.ErrorKind = nil
	withModel.StopReason = nil
	withModel.StopCause = nil
	withModel.HasStopCauseDetail = false
	withModel.StopCauseDetail = ""
	withModel.Aborted = false
	withModel.Turns = counters.Turns
	withModel.LlmAttempts = counters.LlmAttempts
	withModel.Retrying = counters.Retrying
	withModel.StepIndex = counters.StepIndex
	withModel.TurnSteps = counters.TurnSteps
	withModel.StreamingText = ""
	withModel.ThinkingText = ""
	withModel.PendingToolCalls = nil
	withModel.Executing = nil
	withModel.Messages = append(append([]message.Message(nil), s.Messages...), msg)
	withModel.HasOpenLlmNode = false
	withModel.OpenLlmNodeID = ""
	withModel.HasOpenStepNode = false
	withModel.OpenStepNodeID = ""
	// open_turn_node_id deliberately NOT filled: the turn container is
	// opened by TurnStart (which IS the "turn began" event). Filling it here
	// would trip TurnStart's re-entry guard and the tree would never get a
	// turn node.
	withModel.HasOpenTurnNode = false
	withModel.OpenTurnNodeID = ""
	return withModel
}

// transitionUi: the UI-event transition — swap state.ui, share everything
// else. Scroll semantics are "lines from the bottom": 0 = follow the bottom,
// the renderer clamps the upper bound by content height (as the old
// implementation did), so "jump to top" just writes a huge number. The
// picker selection clamps in pickerMoved: compare before adding, so huge
// deltas never overflow.
func transitionUi(s state.AgentState, event action.UiEvent) state.AgentState {
	ui := s.Ui
	switch ev := event.(type) {
	case action.PageToggledEvent:
		if ui.Page == action.UiChat {
			ui.Page = action.UiTrace
		} else {
			ui.Page = action.UiChat
		}
	case action.ExpandToggledEvent:
		ui.Expanded = !ui.Expanded
	case action.ScrolledEvent:
		if ev.Pane == action.UiChat {
			ui.ChatScroll = intMax(ui.ChatScroll+ev.Delta, 0)
		} else {
			ui.TraceScroll = intMax(ui.TraceScroll+ev.Delta, 0)
		}
	case action.ScrollHomeEvent:
		if ev.Pane == action.UiChat {
			ui.ChatScroll = 1000000
		} else {
			ui.TraceScroll = 1000000
		}
	case action.ScrollEndEvent:
		if ev.Pane == action.UiChat {
			ui.ChatScroll = 0
		} else {
			ui.TraceScroll = 0
		}
	case action.PickerOpenedEvent:
		items := append([]action.UiPickerItem(nil), ev.Data.Items...)
		ui.Picker = &state.UiPicker{
			Kind:     ev.Data.Kind,
			Title:    ev.Data.Title,
			Items:    items,
			Selected: ev.Data.Selected,
		}
	case action.PickerClosedEvent:
		ui.Picker = nil
	case action.PickerMovedEvent:
		if ui.Picker != nil {
			moved := *ui.Picker
			pickerMoved(&moved, ev.Delta)
			ui.Picker = &moved
		}
	}
	s.Ui = ui
	return s
}

func pickerMoved(picker *state.UiPicker, delta int) {
	last := intMax(len(picker.Items)-1, 0)
	var selected int
	if delta >= 0 {
		if delta >= last-picker.Selected {
			selected = last
		} else {
			selected = picker.Selected + delta
		}
	} else if delta < -picker.Selected {
		selected = 0
	} else {
		selected = picker.Selected + delta
	}
	picker.Selected = selected
}

// transitionLlmDone handles one completed LLM call.
func transitionLlmDone(s state.AgentState, data action.LlmDoneData, now int64) state.AgentState {
	// Only the thinking phase accepts a model reply. An llm.done arriving
	// during calling-tools is stale (a late reply after abort, a replayed
	// old response): taking over its tool calls or closing the turn there
	// would scramble the running batch's books and leave result-less calls.
	if s.Phase != common.PhaseThinking {
		return s
	}
	part, toolCalls := dedupeToolCallIDs(s, data.Message)
	text := message.ContentsText(part.Content)
	msg := message.AssistantMsg(&part)
	// Success: llm.result hangs under the current step, and it advances the
	// tip. step.end is NOT opened here: with tools, the step isn't over (the
	// tool batch counts into this step too).
	closed := closeLlmSuccess(s, now, text, msg)
	hasTools := len(toolCalls) > 0
	// The user pressed stop (pi-ai hands the partial message back with
	// stop_reason = 'aborted'). Timeout does NOT take this branch: timeouts
	// must be intercepted effect-side and reported as retryable errors.
	aborted := part.StopReason == "aborted"
	// No tool takeover on abort: the user said stop — running `rm -rf` would
	// be absurd.
	continues := hasTools && !aborted
	// No tools = the model finished — the whole turn's endpoint, so close
	// the step now.
	withStep := closed
	if !continues {
		status := trace.StatusOk
		if aborted {
			status = trace.StatusAborted
		}
		withStep = closeStepNode(closed, now, status)
	}
	// Last step: a missing usage keeps the previous one.
	usage := withStep.Usage
	if part.Usage != nil {
		usage = part.Usage
	}
	// Accumulation: any usage adds (aborted included — the tokens were
	// billed).
	sessionUsage := withStep.SessionUsage
	if part.Usage != nil {
		sessionUsage = message.AddUsage(withStep.SessionUsage, *part.Usage)
	}
	withStep.Usage = usage
	withStep.SessionUsage = sessionUsage
	// #80 timing: the error text is cleaned at the NEXT step start /
	// user input / AgentRun — an llm.done that carries an error_message
	// parks it here (visible to decide_compaction's overflow check), while a
	// clean completion keeps the previous error. On abort the parked error
	// is dropped (the user stopped; it is not the model's failure).
	errorValue := withStep.Error
	hasError := withStep.HasError
	if !aborted {
		if part.HasError {
			errorValue = part.ErrorMessage
			hasError = true
		}
	} else {
		errorValue = ""
		hasError = false
	}
	withStep.Error = errorValue
	withStep.HasError = hasError
	stopReason := new(common.StopReason)
	stopCause := new(common.StopCause)
	if continues {
		withStep.StopReason = nil
		withStep.StopCause = nil
		withStep.HasStopCauseDetail = false
		withStep.StopCauseDetail = ""
	} else if aborted {
		*stopReason = common.StopAborted
		withStep.StopReason = stopReason
		*stopCause = common.CauseUser
		withStep.StopCause = stopCause
		withStep.StopCauseDetail = common.StopCauseText(common.CauseUser)
		withStep.HasStopCauseDetail = true
	} else {
		*stopReason = common.StopCompleted
		withStep.StopReason = stopReason
		*stopCause = common.CauseCompleted
		withStep.StopCause = stopCause
		withStep.StopCauseDetail = common.StopCauseText(common.CauseCompleted)
		withStep.HasStopCauseDetail = true
	}
	if continues {
		withStep.Phase = common.PhaseCallingTools
	} else {
		withStep.Phase = common.PhaseIdle
	}
	withStep.Messages = append(append([]message.Message(nil), withStep.Messages...), msg)
	withStep.StreamingText = ""
	withStep.ThinkingText = ""
	withStep.Turns++
	if aborted {
		withStep.PendingToolCalls = nil
	} else {
		withStep.PendingToolCalls = toolCalls
	}
	// The abort must land in state (obs-1): when the provider polls
	// should_abort and hands back a partial message with stop_reason=aborted,
	// AbortRequest may still sit in the queue (the pump is stuck on the
	// running effect). Without setting it here, turn.end would deliver the
	// queued steer/followUp as a new turn, against "don't deliver on
	// interrupt" (an abort before the first byte goes via
	// llm.failed(Aborted) and has no such hole).
	withStep.Aborted = s.Aborted || aborted
	return withStep
}

// transitionLlmFailed handles one failed LLM call.
func transitionLlmFailed(s state.AgentState, data action.LlmFailedData, now int64) state.AgentState {
	kind := data.Kind
	cause := common.CauseFromKind(kind, data.Cause)
	// Kernel-side undo: a failure landing mid-tool-batch (the host had no
	// time to fill results — an effect table without should_abort, a remote
	// host, or plain timing) synthesizes a failure result for every orphan
	// call. Message legality (every toolCall gets a result) is the kernel's
	// guarantee, not the effect's discipline.
	resolvedMessages := resolveOrphanToolCalls(s, now)
	s.Messages = resolvedMessages
	// Only a genuinely running step can retry; a failure on the tools side
	// arrives with open_step_node_id already nil.
	wasLlmAttempt := s.HasOpenStepNode
	canRetry := wasLlmAttempt && common.IsRetryable(kind) && s.LlmAttempts < s.MaxLlmAttempts
	closed := closeLlmFailure(s, now, data.Error, kind, data.NodeID, data.HasNodeID, cause, canRetry)
	if canRetry {
		// Retries don't open a new container: the error already hangs as a
		// child of the current step container, which stays open. The attempt
		// counter bumps HERE — so the next failure's check counts right.
		closed.LlmAttempts++
		closed.Phase = common.PhaseThinking
		closed.HasError = false
		closed.Error = ""
		closed.HasErrorNodeID = false
		closed.ErrorNodeID = ""
		closed.ErrorKind = nil
		closed.Retrying = true
		closed.StreamingText = ""
		closed.ThinkingText = ""
		closed.Executing = nil
		closed.PendingToolCalls = nil
		closed.Aborted = false
		// Still retrying = this turn did NOT stop; don't let the UI think
		// it's over.
		closed.StopReason = nil
		closed.StopCause = nil
		closed.HasStopCauseDetail = false
		closed.StopCauseDetail = ""
		return closed
	}
	// No retry (budget spent / not retryable / tools-side failure) = the
	// step really ends; close the container.
	status := trace.StatusErrored
	if kind == common.KindAborted {
		status = trace.StatusAborted
	}
	withStep := closeStepNode(closed, now, status)
	withStep.Phase = common.PhaseIdle
	withStep.Error = data.Error
	withStep.HasError = true
	withStep.ErrorKind = &kind
	withStep.ErrorNodeID = closed.ErrorNodeID
	withStep.HasErrorNodeID = closed.HasErrorNodeID
	withStep.Retrying = false
	withStep.StreamingText = ""
	withStep.ThinkingText = ""
	withStep.Executing = nil
	withStep.PendingToolCalls = nil
	withStep.Aborted = kind == common.KindAborted
	if kind == common.KindAborted {
		r := common.StopAborted
		withStep.StopReason = &r
	} else {
		r := common.StopErrored
		withStep.StopReason = &r
	}
	c := cause
	withStep.StopCause = &c
	withStep.StopCauseDetail = common.StopCauseText(cause)
	withStep.HasStopCauseDetail = true
	return withStep
}

// transitionLlmGiveup: retries exhausted or not retryable — done, phase to
// idle.
func transitionLlmGiveup(s state.AgentState, data action.LlmFailedData, now int64) state.AgentState {
	cause := common.CauseFromKind(data.Kind, data.Cause)
	// Same discipline as LlmFailed: retries spent mid-batch also resolve
	// orphan calls first.
	resolvedMessages := resolveOrphanToolCalls(s, now)
	s.Messages = resolvedMessages
	// The stop node hangs under the TURN container (same reason as step:
	// the turn is their common parent).
	parentID := s.Trace.TipID
	if s.HasOpenTurnNode {
		parentID = s.OpenTurnNodeID
	}
	tree, _ := trace.Append(
		s.Trace, parentID, trace.KindStop, trace.StatusOk,
		data.Error, now,
		trace.WithDetail(data.Error),
		// Like error nodes, the cause goes into meta: the tree itself shows
		// "the user stopped this" vs "the model broke".
		trace.WithMeta([]trace.MetaPair{
			{Key: "kind", Value: data.Kind.Name()},
			{Key: "cause", Value: cause.Name()},
		}),
		trace.WithEndedAt(now),
	)
	s.Trace = tree
	// Retries spent = this step really ended; close the step container too.
	status := trace.StatusErrored
	if data.Kind == common.KindAborted {
		status = trace.StatusAborted
	}
	withStep := closeStepNode(s, now, status)
	withStep.Phase = common.PhaseIdle
	withStep.Error = data.Error
	withStep.HasError = true
	withStep.ErrorKind = &data.Kind
	withStep.Retrying = false
	withStep.StreamingText = ""
	withStep.ThinkingText = ""
	withStep.Executing = nil
	withStep.PendingToolCalls = nil
	if data.Kind == common.KindAborted {
		r := common.StopAborted
		withStep.StopReason = &r
	} else {
		r := common.StopErrored
		withStep.StopReason = &r
	}
	c := cause
	withStep.StopCause = &c
	withStep.StopCauseDetail = common.StopCauseText(cause)
	withStep.HasStopCauseDetail = true
	return withStep
}

// transitionToolResult handles one tool result.
func transitionToolResult(s state.AgentState, result message.ToolResultPart, now int64) state.AgentState {
	// Duplicate toolResults are silently ignored: normally unreachable
	// (llm.done already renamed duplicate ids). Dropping a tool result makes
	// the message sequence illegal, so dedup belongs at this layer.
	for _, m := range s.Messages {
		if id, ok := m.ToolResultID(); ok && id == result.ToolCallID {
			return s
		}
	}
	// Unowned result rejection: an id not in the current batch's pending
	// list (wrong id from the host, stale message, or malicious injection) —
	// appending it would make the next request "result without call",
	// illegal. P4's kernel-side enforcement point: better lost than wrong.
	matched := false
	for _, call := range s.PendingToolCalls {
		if call.ID == result.ToolCallID {
			matched = true
			break
		}
	}
	if !matched {
		return s
	}
	openID := ""
	if id, ok := s.OpenToolNodeIDs[result.ToolCallID]; ok {
		openID = id
	}
	text := message.ContentsText(result.Content)
	nodeStatus := trace.StatusOk
	if result.IsError {
		nodeStatus = trace.StatusErrored
	}
	nodeTrace := s.Trace
	// On failure the attempt node itself must be marked error, not ok: trace
	// rendering reads sibling statuses to decide forks; a failure child
	// under an ok parent is self-contradictory.
	if openID != "" {
		nodeTrace = trace.Patch(nodeTrace, openID,
			trace.PatchStatus(nodeStatus), trace.PatchEndedAt(now))
	}
	// A tool failure is also an error node (it likewise does not advance the
	// tip); success is the tool.result.
	var tree trace.Tree
	var node trace.Node
	if result.IsError {
		tree, node = trace.Append(
			nodeTrace, openID, trace.KindError, trace.StatusErrored,
			message.ContentsText(result.Content), now,
			trace.WithDetail(text),
			trace.WithMessage(message.ToolResultMsg(&result)),
			trace.WithMeta([]trace.MetaPair{{Key: "tool", Value: result.ToolName}}),
			trace.WithEndedAt(now),
		)
	} else {
		tree, node = trace.Append(
			nodeTrace, openID, trace.KindToolResult, trace.StatusOk,
			common.Summarize(text), now,
			trace.WithDetail(text),
			trace.WithMessage(message.ToolResultMsg(&result)),
			trace.WithMeta([]trace.MetaPair{{Key: "tool", Value: result.ToolName}}),
			trace.WithEndedAt(now),
		)
	}
	// Duration: ToolStart's stamp lives on the trace node — the only place
	// that holds both "started" and "ended". Take it, then drop it.
	var toolTimings map[string]int64
	keepTimings := true
	if openID != "" {
		if startNode, ok := s.Trace.Nodes[openID]; ok {
			if now >= startNode.CreatedAt {
				toolTimings = make(map[string]int64, len(s.ToolTimings)+1)
				for k, v := range s.ToolTimings {
					toolTimings[k] = v
				}
				toolTimings[result.ToolCallID] = now - startNode.CreatedAt
				keepTimings = false
			}
		}
	}
	if keepTimings {
		toolTimings = s.ToolTimings
	}
	if s.OpenToolNodeIDs != nil {
		s.OpenToolNodeIDs = cloneStringMap(s.OpenToolNodeIDs)
		delete(s.OpenToolNodeIDs, result.ToolCallID)
	}
	if s.ToolProgress != nil {
		s.ToolProgress = cloneProgressMap(s.ToolProgress)
		delete(s.ToolProgress, result.ToolCallID)
	}
	// Tool count +1: the step.end label writes "how many tools this step
	// ran", and by tool.batch.done the container is already closed — so it
	// accumulates on each result.
	s.StepToolCalls++
	s.ToolTimings = toolTimings
	s.Trace = tree
	if result.IsError {
		s.ErrorNodeID = node.ID
		s.HasErrorNodeID = true
	}
	remaining := s.Executing[:0:0]
	for _, tool := range s.Executing {
		if tool.Call.ID != result.ToolCallID {
			remaining = append(remaining, tool)
		}
	}
	s.Executing = remaining
	remainingCalls := s.PendingToolCalls[:0:0]
	for _, call := range s.PendingToolCalls {
		if call.ID != result.ToolCallID {
			remainingCalls = append(remainingCalls, call)
		}
	}
	s.PendingToolCalls = remainingCalls
	s.Messages = append(append([]message.Message(nil), s.Messages...), message.ToolResultMsg(&result))
	return s
}

// transitionToolBatchDone handles one finished batch.
func transitionToolBatchDone(s state.AgentState, _count int, now int64) state.AgentState {
	if s.Phase != common.PhaseCallingTools {
		return s
	}
	// Kernel-side undo (batch close): the host reports the batch finished
	// but some calls never returned results (host crash / hook-less effect
	// table / timing disorder) — the kernel synthesizes failure results for
	// the orphans. P1/P4 never depends on the host's discipline.
	resolvedMessages := resolveOrphanToolCalls(s, now)
	openTools := cloneStringMap(s.OpenToolNodeIDs)
	progress := cloneProgressMap(s.ToolProgress)
	for _, call := range s.PendingToolCalls {
		delete(openTools, call.ID)
		delete(progress, call.ID)
	}
	s.Messages = resolvedMessages
	s.PendingToolCalls = nil
	s.Executing = nil
	s.OpenToolNodeIDs = openTools
	s.ToolProgress = progress
	// The user's interruption reached the end of the batch: abort.request
	// already raised the flag, but the tool batch still finished normally
	// (no should_abort hook effect-side, or the interruption landed right
	// after the last tool). The kernel closes shop explicitly here: no next
	// LLM call — should_abort would cut it anyway, costing one extra request
	// and one aborted node on the tree. The undo semantics (every toolCall
	// has a result) are already guaranteed by the tool.result layer.
	if s.Aborted {
		closed := closeStepNode(s, now, trace.StatusAborted)
		parentID := closed.Trace.TipID
		if s.HasOpenTurnNode {
			parentID = s.OpenTurnNodeID
		}
		tree, _ := trace.Append(
			closed.Trace, parentID, trace.KindStop, trace.StatusOk,
			"用户中断", now,
			trace.WithDetail("用户在工具批次执行期间中断，批次跑完后收工。"),
			trace.WithMeta([]trace.MetaPair{
				{Key: "kind", Value: common.KindAborted.Name()},
				{Key: "cause", Value: common.CauseUser.Name()},
			}),
			trace.WithEndedAt(now),
		)
		closed.Trace = tree
		closed.Phase = common.PhaseIdle
		closed.Error = "用户中断"
		closed.HasError = true
		kind := common.KindAborted
		closed.ErrorKind = &kind
		closed.Retrying = false
		closed.StreamingText = ""
		closed.ThinkingText = ""
		closed.Executing = nil
		r := common.StopAborted
		closed.StopReason = &r
		c := common.CauseUser
		closed.StopCause = &c
		closed.StopCauseDetail = common.StopCauseText(common.CauseUser)
		closed.HasStopCauseDetail = true
		closed.LlmAttempts = 0
		return closed
	}
	// Tools done = this step's span is over (the LLM call and its tool batch
	// are both in). Retry count resets here (the next step starts from
	// attempt 1). Phase stays thinking: wiring sees it and fires step.start
	// (then agent.run).
	closed := closeStepNode(s, now, trace.StatusOk)
	if maxTurnsReached(s) {
		// Hit the cap: leave a stop node (advances the tip) so "why did it
		// stop" is on the tree too.
		parentID := closed.Trace.TipID
		if s.HasOpenTurnNode {
			parentID = s.OpenTurnNodeID
		}
		tree, _ := trace.Append(
			closed.Trace, parentID, trace.KindStop, trace.StatusOk,
			fmt.Sprintf("已达单回合上限（%d 轮）", s.Turns), now,
			trace.WithEndedAt(now),
		)
		detail := fmt.Sprintf("已达单回合轮数上限（%d 轮 LLM 调用），停止。", s.Turns)
		closed.Trace = tree
		closed.Phase = common.PhaseIdle
		closed.Error = detail
		closed.HasError = true
		closed.ErrorKind = nil
		r := common.StopMaxTurns
		closed.StopReason = &r
		c := common.CauseMaxTurns
		closed.StopCause = &c
		closed.StopCauseDetail = common.StopCauseText(common.CauseMaxTurns)
		closed.HasStopCauseDetail = true
		closed.LlmAttempts = 0
		return closed
	}
	closed.Phase = common.PhaseThinking
	closed.StreamingText = ""
	closed.ThinkingText = ""
	closed.LlmAttempts = 0
	return closed
}

// transitionSessionRestored restores a persisted session.
func transitionSessionRestored(s state.AgentState, data action.SessionRestoredData, _now int64) state.AgentState {
	toolNames := make([]string, 0, len(data.Tools))
	for _, tool := range data.Tools {
		toolNames = append(toolNames, tool.Name)
	}
	// Rebuild a CLEAN state via CreateInitialState (fresh stream buffers /
	// queues / open containers / temp maps), then overlay the restored
	// fields.
	base := state.CreateInitialState(state.InitialStateOptions{
		SystemPrompt:   data.Prompt.SystemPrompt,
		ProviderName:   data.Model.Provider,
		ModelID:        data.Model.ModelID,
		ThinkingLevel:  data.Model.ThinkingLevel,
		ToolNames:      toolNames,
		MaxTurns:       s.MaxTurns,
		MaxLlmAttempts: s.MaxLlmAttempts,
		LlmTimeoutMs:   s.LlmTimeoutMs,
		SessionID:      data.Trace.SessionID,
		Cwd:            s.Cwd,
		SessionPath:    s.SessionPath,
		Trace:          func() *trace.Tree { t := trace.RecomputeTip(data.Trace); return &t }(),
	})
	headTools := append([]action.PromptToolDefinition(nil), data.Prompt.Tools...)
	tools := append([]action.PromptToolDefinition(nil), data.Tools...)
	base.Prompt = state.PromptState{
		SystemPrompt: data.Prompt.SystemPrompt,
		Tools:        tools,
		HeadTools:    headTools,
		HasHeadTools: true,
		// The transcript has already declared the "current" set (the
		// mid-history change system messages are in messages too).
		DeclaredTools: tools,
		Seeded:        true,
	}
	base.Messages = append([]message.Message(nil), data.Messages...)
	base.TraceBegun = true
	base.CompactSettings = s.CompactSettings
	base.PersistedSeq = data.PersistedSeq
	// Session accumulation rides in from the file (compacted-away history +
	// every summary call); usage (last step) stays nil — this process hasn't
	// called the model yet.
	base.SessionUsage = data.Usage
	base.TotalSteps = trace.StatsOf(data.Trace).Steps
	// The UI keeps page / expanded, but scroll and pickers zero: a freshly
	// swapped conversation makes the old viewport meaningless.
	base.Ui = state.UiState{Page: s.Ui.Page, Expanded: s.Ui.Expanded}
	return applyModelSpec(base, data.Model)
}

// transitionCompactRequest starts one compaction.
func transitionCompactRequest(s state.AgentState, reason compact.CompactReason, now int64) state.AgentState {
	// Guard one: no compaction inside compaction — two summaries off the
	// same history, the later overwrites the earlier, wasted money and lost
	// information.
	// Guard two: no compaction while the loop is running — compaction swaps
	// messages wholesale, and the in-flight request would come home to a
	// history it never asked for; a tool.result would miss its id.
	if s.Compacting || s.Phase != common.PhaseIdle {
		s.CompactRequested = false
		return s
	}
	settings := compact.EffectiveSettings(s.CompactSettings, s.Model.ContextWindow)
	plan := compact.PlanCut(s.Messages, settings.KeepRecentTokens)
	// Open the pending node BEFORE waiting for the result, not after: dying
	// mid-compaction would leave nothing — "compaction began" is itself a
	// fact that belongs on the tree.
	tree, node := trace.Append(
		s.Trace, s.Trace.TipID, trace.KindCompact, trace.StatusPending,
		reason.Text(), now,
		trace.WithMeta([]trace.MetaPair{{Key: "reason", Value: reason.Name()}}),
	)
	s.Trace = tree
	s.Compacting = true
	s.CompactRequested = true
	s.CompactReason = &reason
	s.CompactPlan = plan
	s.OpenCompactNodeID = node.ID
	s.HasOpenCompactNode = true
	return s
}

// transitionCompactDone applies the compaction result.
func transitionCompactDone(s state.AgentState, data action.CompactDoneData, _now int64) state.AgentState {
	if !s.Compacting {
		return s
	}
	reason := compact.ReasonManual
	if s.CompactReason != nil {
		reason = *s.CompactReason
	}
	why := reason.Text()
	nothing := data.SummarizedCount == 0
	label := fmt.Sprintf("%s压缩：%d 条 → %d 条", why, data.SummarizedCount, data.KeptCount)
	if nothing {
		label = why + "压缩：没什么可压的"
	}
	// Rewrite that pending node IN PLACE (no second node): compaction is one
	// node end to end. It goes pending → ok and thus advances the tip — the
	// post-compaction line grows out of the summary.
	nodeTrace := s.Trace
	if s.HasOpenCompactNode {
		nodeTrace = trace.Patch(nodeTrace, s.OpenCompactNodeID,
			trace.PatchStatus(trace.StatusOk),
			trace.PatchLabel(label),
			trace.PatchDetail(data.Summary),
			trace.PatchMeta([]trace.MetaPair{
				{Key: "reason", Value: reason.Name()},
				{Key: "summarized", Value: fmt.Sprintf("%d", data.SummarizedCount)},
				{Key: "kept", Value: fmt.Sprintf("%d", data.KeptCount)},
				{Key: "tokensBefore", Value: fmt.Sprintf("%d", data.TokensBefore)},
			}),
			trace.PatchEndedAt(_now),
		)
	}
	// Last step = the summary call (current behavior).
	usage := s.Usage
	if data.Usage != nil {
		u := *data.Usage
		usage = &u
	}
	sessionUsage := s.SessionUsage
	if data.Usage != nil {
		sessionUsage = message.AddUsage(s.SessionUsage, *data.Usage)
	}
	s.Trace = nodeTrace
	s.Compacting = false
	s.CompactRequested = false
	s.CompactReason = nil
	s.CompactPlan = nil
	s.OpenCompactNodeID = ""
	s.HasOpenCompactNode = false
	s.Messages = data.Messages
	s.Usage = usage
	s.SessionUsage = sessionUsage
	s.LastCompaction = &state.CompactionRecord{
		Reason:          reason,
		SummarizedCount: data.SummarizedCount,
		KeptCount:       data.KeptCount,
		TokensBefore:    data.TokensBefore,
		Usage:           data.Usage,
	}
	// The epoch advances only when history actually changed: the persister
	// writes a compact record on it.
	if !nothing {
		s.CompactionEpoch++
	}
	// A successful compaction never touches error / stop_reason / stop_cause:
	// it is not "the outcome of a dialogue round".
	return s
}

// transitionCompactFailed: the conversation stays untouched.
func transitionCompactFailed(s state.AgentState, data action.CompactFailedData, now int64) state.AgentState {
	if !s.Compacting {
		return s
	}
	nodeID := ""
	hasNode := s.HasOpenCompactNode
	if hasNode {
		nodeID = s.OpenCompactNodeID
	}
	nodeTrace := s.Trace
	if hasNode {
		nodeTrace = trace.Patch(nodeTrace, nodeID, trace.PatchStatus(trace.StatusErrored), trace.PatchEndedAt(now))
	}
	tree, errorNode := trace.Append(
		nodeTrace, nodeID, trace.KindError, trace.StatusErrored,
		data.Error, now,
		trace.WithDetail(data.Error),
		trace.WithMeta([]trace.MetaPair{{Key: "kind", Value: "compact-error"}, {Key: "cause", Value: "compact-error"}}),
		trace.WithEndedAt(now),
	)
	s.Trace = tree
	s.Compacting = false
	s.CompactRequested = false
	s.CompactReason = nil
	s.CompactPlan = nil
	s.OpenCompactNodeID = ""
	s.HasOpenCompactNode = false
	// messages untouched by one byte: a half-written summary in history is
	// worse than no compaction.
	s.Error = data.Error
	s.HasError = true
	s.ErrorNodeID = errorNode.ID
	s.HasErrorNodeID = true
	s.ErrorKind = nil
	s.StopReason = nil
	c := common.CauseCompactError
	s.StopCause = &c
	s.StopCauseDetail = common.StopCauseText(common.CauseCompactError)
	s.HasStopCauseDetail = true
	return s
}

// ResolveOrphanToolCalls: when an LLM failure lands mid-tool-batch, synthesize
// one failure toolResult for every orphan call (no result yet) and append it
// to messages; returns the repaired array. Non-calling-tools phases (or no
// orphans) return the messages unchanged.
//
// This is P1/P4's (result pairing and protocol legality) kernel-side
// enforcement point: after this transition, messages never keeps an unowned
// call, whether or not the host effect filled its results.
func ResolveOrphanToolCalls(s state.AgentState, now int64) []message.Message {
	return resolveOrphanToolCalls(s, now)
}

func resolveOrphanToolCalls(s state.AgentState, now int64) []message.Message {
	if s.Phase != common.PhaseCallingTools {
		return s.Messages
	}
	messages := s.Messages
	changed := false
	for _, call := range s.PendingToolCalls {
		hasResult := false
		for _, m := range s.Messages {
			if id, ok := m.ToolResultID(); ok && id == call.ID {
				hasResult = true
				break
			}
		}
		if hasResult {
			continue
		}
		if !changed {
			messages = append([]message.Message(nil), s.Messages...)
			changed = true
		}
		messages = append(messages, message.ToolResultMsg(&message.ToolResultPart{
			ToolCallID: call.ID,
			ToolName:   call.Name,
			Content:    []message.Content{message.TextContent("中断，未执行")},
			IsError:    true,
			Timestamp:  now,
		}))
	}
	return messages
}
