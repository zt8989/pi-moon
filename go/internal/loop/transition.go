// transition.go ports core/loop/transition.mbt: the state transition table —
// action → next state (pure function, no Cmd produced).
//
// One handler per action, all in one switch — kept apart from the wiring
// table, with reduce() joining the two: WIRING READS THE POST-TRANSITION
// STATE. Reason: facts like LlmFailed's retrying are computed by the very
// transition that just ran; handing wiring the old state would mean it never
// sees the new facts and the retry never fires.
package loop

import (
	"fmt"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

func dropFirst(items []state.QueuedInput) []state.QueuedInput {
	if len(items) == 0 {
		return items
	}
	// Keep everything after the head (MoonBit drop_first); a make(len:0)
	// + copy would copy nothing and silently wipe the whole queue.
	out := make([]state.QueuedInput, len(items)-1)
	copy(out, items[1:])
	return out
}

func queueHead(items []state.QueuedInput) (state.QueuedInput, bool) {
	if len(items) == 0 {
		return state.QueuedInput{}, false
	}
	return items[0], true
}

func maxTurnsReached(s state.AgentState) bool {
	return s.MaxTurns != nil && s.Turns >= *s.MaxTurns
}

func intMax(a, b int) int {
	if a > b {
		return a
	}
	return b
}

// Transition is the migration table entry.
func Transition(s state.AgentState, a action.AgentAction, now int64) state.AgentState {
	switch act := a.(type) {
	// ── loading ──
	case action.PromptInitAction:
		prompt := state.PromptState{
			SystemPrompt: act.Data.SystemPrompt,
			Tools:        act.Data.Tools,
			// The load-time batch is kept SEPARATELY: the prompt head's
			// toolsAdded uses it and never moves afterwards.
			HeadTools:     act.Data.Tools,
			HasHeadTools:  true,
			DeclaredTools: act.Data.Tools,
			Seeded:        true,
		}
		toolNames := make([]string, 0, len(act.Data.Tools))
		for _, tool := range act.Data.Tools {
			toolNames = append(toolNames, tool.Name)
		}
		// A tree ALREADY open (hot reload): append the new nodes right away —
		// old nodes are never rewritten. The very first load skips this: the
		// tree isn't open yet, and the first user.message backfills it.
		if s.TraceBegun {
			s.Trace = appendPromptNodes(s.Trace, prompt, now)
		}
		s.Prompt = prompt
		s.SystemPrompt = prompt.SystemPrompt
		s.ToolNames = toolNames
		return s

	case action.ModelInitAction:
		return applyModelSpec(s, act.Spec)

	case action.ModelChangedAction:
		next := applyModelSpec(s, act.Spec)
		// Mark only when the tree is open; a closed tree lets begin_trace
		// read the effective version at open time.
		if s.TraceBegun {
			next.ModelTraceDirty = true
		}
		return next

	case action.ThinkingChangedAction:
		s.Model.ThinkingLevel = act.Level
		s.ThinkingLevel = act.Level
		if s.TraceBegun {
			s.ModelTraceDirty = true
		}
		return s

	// ── user input ──
	case action.UserMessageAction:
		// W3: a user line arriving mid-turn is no longer silently dropped by
		// the phase guard — same shape as QueueInput's running branch: queue
		// as steer, delivered by tool.batch.done / turn.end. Real-world
		// shape: two 0ms-apart /api/send calls on idle both enqueue before
		// the pump reduces the first; reducing the second sees phase ==
		// Thinking. Pre-fix it returned unchanged: messages / trace / file
		// all missed it while SSE and HTTP both claimed success. The
		// compacting rejection stays in transitionUserMessage (compaction
		// swaps messages wholesale).
		if s.Phase != common.PhaseIdle && !s.Compacting {
			item := state.QueuedInput{Text: act.Input.Text, Content: act.Input.Content, At: now}
			s.SteerQueue = append(append([]state.QueuedInput(nil), s.SteerQueue...), item)
			return s
		}
		return transitionUserMessage(s, act.Input, now)

	case action.QueueInputAction:
		// Queue input at idle = the user is waiting for a turn: convert into
		// ordinary input directly — not an interruption but "continuing".
		// At idle neither tool.batch.done nor llm.done will fire to deliver it.
		if s.Phase == common.PhaseIdle {
			return transitionUserMessage(s, action.UserInput{Text: act.Input.Text, Content: act.Input.Content}, now)
		}
		item := state.QueuedInput{Text: act.Input.Text, Content: act.Input.Content, At: now}
		if act.Input.Kind == common.Steer {
			s.SteerQueue = append(append([]state.QueuedInput(nil), s.SteerQueue...), item)
		} else {
			s.FollowUpQueue = append(append([]state.QueuedInput(nil), s.FollowUpQueue...), item)
		}
		return s

	case action.QueueDeliveredAction:
		// Re-entry guard: one delivery already in flight takes no new one —
		// otherwise mashing "take from queue" twice sends the same message
		// twice.
		if s.DeliveringInput != nil {
			return s
		}
		isSteer := act.Input.Kind == common.Steer
		content := act.Input.Content
		if len(content) == 0 {
			content = []message.Content{message.TextContent(act.Input.Text)}
		}
		msg := message.UserMsg(&message.UserPart{Content: content, Timestamp: now})
		withModel := flushModelChange(s, now)
		// A steer's user node hangs under the CURRENT turn container (it is
		// an extra input of this turn); a followUp's is the START of a new
		// turn, so it hangs under the tip.
		parentID := withModel.Trace.TipID
		if isSteer && s.HasOpenTurnNode {
			parentID = s.OpenTurnNodeID
		}
		queuedLabel := "followUp: "
		if isSteer {
			queuedLabel = "steer: "
		}
		tree, _ := trace.Append(
			withModel.Trace, parentID, trace.KindUser, trace.StatusOk,
			queuedLabel+common.Summarize(act.Input.Text), now,
			trace.WithDetail(act.Input.Text),
			trace.WithMessage(msg),
			trace.WithMeta([]trace.MetaPair{{Key: "queued", Value: act.Input.Kind.Name()}}),
			trace.WithEndedAt(now),
		)
		base := withModel
		base.Trace = tree
		base.Messages = append(append([]message.Message(nil), s.Messages...), msg)
		base.DeliveringInput = nil
		base.DeliveringAs = nil
		if isSteer {
			base.SteerQueue = dropFirst(s.SteerQueue)
		} else {
			base.FollowUpQueue = dropFirst(s.FollowUpQueue)
		}
		if isSteer {
			// Steer doesn't touch the turn container: it belongs to the
			// CURRENT turn. But the phase must leave idle — "continuing"
			// itself means there is work to do.
			base.Phase = common.PhaseThinking
			return base
		}
		// A followUp OPENS A NEW TURN — so the old container must close
		// first. Otherwise the new container would hit StepStart's re-entry
		// guard, and the tree would show a turn that never closes.
		closed := closeTurnNode(base, now, common.TurnCompleted, common.TurnReasonText(common.TurnCompleted))
		tree, node := trace.Append(
			closed.Trace, closed.Trace.TipID, trace.KindTurnStart, trace.StatusPending,
			fmt.Sprintf("回合 %d", closed.TurnIndex+1), now,
		)
		closed.Trace = tree
		closed.OpenTurnNodeID = node.ID
		closed.HasOpenTurnNode = true
		closed.OpenTurnSeq = closed.TurnIndex + 1
		closed.HasOpenTurnSeq = true
		closed.TurnIndex++
		counters := newTurnCounters()
		closed.Turns = counters.Turns
		closed.LlmAttempts = counters.LlmAttempts
		closed.Retrying = counters.Retrying
		closed.StepIndex = counters.StepIndex
		closed.TurnSteps = counters.TurnSteps
		return closed

	case action.QueueClearAction:
		if len(s.SteerQueue) == 0 && len(s.FollowUpQueue) == 0 {
			return s
		}
		// Clearing = these inputs are never delivered, but they must NOT
		// vanish (R8-m3): every queued input leaves one trace node, full text
		// in detail. Not into messages: it never reached the model, and a
		// resume must not conjure it into the context. Parent is the tip (the
		// turn has closed by now); status Aborted: queued once, never ran.
		tree := s.Trace
		for _, q := range []struct {
			label string
			items []state.QueuedInput
		}{{"steer", s.SteerQueue}, {"followUp", s.FollowUpQueue}} {
			for _, item := range q.items {
				tree, _ = trace.Append(
					tree, tree.TipID, trace.KindUser, trace.StatusAborted,
					q.label+"（清队未投递）： "+common.Summarize(item.Text), now,
					trace.WithDetail(item.Text),
					trace.WithMeta([]trace.MetaPair{
						{Key: "queued", Value: q.label},
						{Key: "undelivered", Value: "true"},
					}),
					trace.WithEndedAt(now),
				)
			}
		}
		s.Trace = tree
		s.SteerQueue = nil
		s.FollowUpQueue = nil
		return s

	// ── turn / step ──
	case action.TurnStartAction:
		// A turn already running: don't open another.
		if s.HasOpenTurnNode {
			return s
		}
		// turn.start at idle is a stale message: the turn flow
		// (user.message / queue.delivered / turn.continue) always pushes the
		// phase to thinking first. A stray container would leave a tail on
		// idle.
		if s.Phase == common.PhaseIdle {
			return s
		}
		turnIndex := s.TurnIndex + 1
		// The "model / level changed" entry lands BEFORE the container — the
		// tree's model.init says "this round ran on this", so it goes above
		// turn.start.
		withModel := flushModelChange(s, now)
		tree, node := trace.Append(
			withModel.Trace, withModel.Trace.TipID, trace.KindTurnStart, trace.StatusPending,
			fmt.Sprintf("回合 %d", turnIndex), now,
		)
		withModel.Trace = tree
		withModel.OpenTurnNodeID = node.ID
		withModel.HasOpenTurnNode = true
		withModel.TurnIndex = turnIndex
		// A new turn counts steps from scratch (turn_index is session-level
		// and never resets).
		withModel.StepIndex = 0
		withModel.TurnSteps = 0
		return withModel

	case action.TurnEndAction:
		if !s.HasOpenTurnNode {
			return s
		}
		// The outcome derives from state: stop_reason says which class of
		// stop, stop_cause refines it.
		var reason common.TurnEndReason
		if s.StopCause != nil {
			switch *s.StopCause {
			case common.CauseMaxTurns:
				reason = common.TurnMaxTurns
			case common.CauseCompleted:
				reason = common.TurnCompleted
			default:
				reason = turnEndReasonFromStop(s)
			}
		} else {
			reason = turnEndReasonFromStop(s)
		}
		closed := closeTurnNode(s, now, reason, common.TurnReasonText(reason))
		// After closing, followUp opens the next turn — done in THIS
		// transition, not in wiring. The path is triggered by llm.done /
		// llm.failed / tool.batch.done, and actions redispatched from those
		// effects would leave the old turn unflushed. followUp wins; when
		// there is none, steer still delivers: steer's normal moment is
		// tool.batch.done, but the model may just finish (no tool batch) and
		// the line would sit in the queue forever. To the user it is "the
		// next line said during generation", same landing spot as followUp.
		//
		// But NOT when interrupted: the user pressed Esc — "this turn ends
		// here". Auto-delivering queued lines as a new turn would undo the
		// cancel. The queues stay untouched: idle Esc hands lines back to the
		// input box, /continue restarts. This is async safety's "cancel
		// completeness": cancelling must stop the current action AND must not
		// release the actions queued behind it.
		if s.Aborted {
			closed.StepIndex = 0
			closed.TurnSteps = s.TurnSteps
			return closed
		}
		kind := common.Steer
		if _, ok := queueHead(s.FollowUpQueue); ok {
			kind = common.FollowUp
		}
		queued, ok := queueHead(s.FollowUpQueue)
		if !ok {
			queued, ok = queueHead(s.SteerQueue)
		}
		if !ok {
			closed.StepIndex = 0
			closed.TurnSteps = s.TurnSteps
			return closed
		}
		flushed := flushModelChange(closed, now)
		// A new turn may inherit a half-open call from the previous one
		// (zombie close: a late duplicate llm.done was rejected by the phase
		// guard while wiring still fires turn.end; a tool batch may also have
		// been cut). Same repair as transitionUserMessage: fill in "tool gave
		// no result", otherwise the next request is an illegal message
		// sequence (post-W3 the second send of an idle double-fire also goes
		// through this delivery).
		repaired := repairTailToolCalls(closed.Messages, now)
		messages := closed.Messages
		if repaired != nil {
			messages = repaired
		}
		content := queued.Content
		if len(content) == 0 {
			content = []message.Content{message.TextContent(queued.Text)}
		}
		msg := message.UserMsg(&message.UserPart{Content: content, Timestamp: now})
		label := "followUp: "
		if kind == common.Steer {
			label = "steer: "
		}
		// Insert the line as a user message first (it opens the new turn),
		// THEN open the turn container — so the user node precedes turn.start
		// on the tree.
		userTree, _ := trace.Append(
			flushed.Trace, flushed.Trace.TipID, trace.KindUser, trace.StatusOk,
			label+common.Summarize(queued.Text), now,
			trace.WithDetail(queued.Text),
			trace.WithMessage(msg),
			trace.WithMeta([]trace.MetaPair{{Key: "queued", Value: kind.Name()}}),
			trace.WithEndedAt(now),
		)
		openedTree, openedNode := trace.Append(
			userTree, userTree.TipID, trace.KindTurnStart, trace.StatusPending,
			fmt.Sprintf("回合 %d", closed.TurnIndex+1), now,
		)
		counters := newTurnCounters()
		flushed.Trace = openedTree
		flushed.OpenTurnNodeID = openedNode.ID
		flushed.HasOpenTurnNode = true
		flushed.OpenTurnSeq = closed.TurnIndex + 1
		flushed.HasOpenTurnSeq = true
		flushed.TurnIndex = closed.TurnIndex + 1
		flushed.Turns = counters.Turns
		flushed.LlmAttempts = counters.LlmAttempts
		flushed.Retrying = counters.Retrying
		flushed.StepIndex = counters.StepIndex
		flushed.TurnSteps = counters.TurnSteps
		flushed.Messages = append(append([]message.Message(nil), messages...), msg)
		if kind == common.FollowUp {
			flushed.FollowUpQueue = dropFirst(closed.FollowUpQueue)
		} else {
			flushed.SteerQueue = dropFirst(closed.SteerQueue)
		}
		// The new line voids the previous turn's stop reason.
		flushed.StopReason = nil
		flushed.StopCause = nil
		flushed.HasStopCauseDetail = false
		flushed.StopCauseDetail = ""
		// The phase must leave idle, or waitForIdle would return early.
		flushed.Phase = common.PhaseThinking
		return flushed

	case action.TurnContinueAction:
		// Three guards: running → don't resume (would open a second parallel
		// loop); compacting → no; empty history → no.
		if s.Phase != common.PhaseIdle || s.Compacting || len(s.Messages) == 0 {
			return s
		}
		begun := beginTrace(s, now)
		s.Trace = begun
		withModel := flushModelChange(s, now)
		// Stopped mid-tool-call (the classic killed-process scene): fill in
		// "tool gave no result", otherwise the next request is illegal.
		repaired := repairTailToolCalls(withModel.Messages, now)
		if repaired != nil {
			withModel.Messages = repaired
		}
		counters := newTurnCounters()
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
		withModel.HasOpenLlmNode = false
		withModel.OpenLlmNodeID = ""
		withModel.HasOpenStepNode = false
		withModel.OpenStepNodeID = ""
		withModel.HasOpenTurnNode = false
		withModel.OpenTurnNodeID = ""
		return withModel

	case action.StepStartAction:
		// Re-entry guard: no new container while the previous step is open.
		// Retries don't come through here (the container stays open; wiring
		// only adds agent.run).
		if s.HasOpenStepNode {
			return s
		}
		// step.start at idle is a stale message (wiring only fires it inside
		// the turn flow) — an orphan container without a turn would break
		// "idle leaves no tail".
		if s.Phase == common.PhaseIdle && !s.HasOpenTurnNode {
			return s
		}
		base := s
		// Close the previous turn first (idempotently).
		//
		// "Opened a new turn but the previous one is not yet closed" is a
		// real intermediate state — the reducer opens the new container
		// directly on followUp, and sending turn.end to the old turn is
		// unreachable on that path. Hook the close onto the inevitable
		// "new turn is followed by step.start" edge.
		if s.HasOpenTurnNode && s.HasOpenTurnSeq && s.OpenTurnSeq < s.TurnIndex {
			base = closeTurnNode(base, now, common.TurnCompleted, common.TurnReasonText(common.TurnCompleted))
		}
		opened, _ := openStepNode(base, now)
		// A new step starts clean (the previous step's red error must not
		// leak into the new container).
		opened.HasError = false
		opened.Error = ""
		opened.HasErrorNodeID = false
		opened.ErrorNodeID = ""
		opened.ErrorKind = nil
		opened.Aborted = false
		return opened

	case action.StepEndAction:
		closed := closeStepNode(s, now, trace.NodeStatus(act.Data.Status))
		// (Faithfully preserved quirk: this handler resets turn_steps back to
		// the pre-close value, cancelling close_step_node's increment —
		// nothing dispatches step.end today, the handler is ported as-is.)
		closed.TurnSteps = s.TurnSteps
		return closed

	case action.AbortRequestAction:
		// Only records the flag: the actual cutting (network stream / process
		// kill) is the effect side's should_abort closure polling the same
		// fact. The kernel here only "knows" — afterwards tool.batch.done
		// sees aborted and closes the turn instead of starting the next step.
		// executing / pending_tool_calls are NOT cleared: every toolCall must
		// get a result (message legality); they close on the tool.result /
		// batch-end paths.
		s.Aborted = true
		return s

	case action.AgentRunAction:
		// The request is about to go out — the tool-set delta must be
		// declared at THIS moment (messages appended only).
		//
		// This must happen BEFORE the re-entry guard: in the real flow
		// StepStart just opened the step container, so open_step_node_id is
		// set and the guard would skip the state reset below — but the tool
		// declaration must not be skipped (tools.changed would never reach
		// the model).
		messages, declared := withToolDeclarations(s, now)
		s.Messages = messages
		s.Prompt.DeclaredTools = declared
		// Re-entry guard: don't reopen while the previous step is still open
		// (the declaration landed).
		if s.Phase == common.PhaseThinking && s.HasOpenStepNode {
			return s
		}
		// Phase guard: agent.run belongs to the thinking phase. An agent.run
		// barging in during calling-tools would reset the phase and wipe the
		// running batch's books — that's where orphan calls come from.
		// Wiring fires commands for ignored actions too, so the kernel must
		// reject here and not count on the sender's discipline.
		if s.Phase != common.PhaseThinking {
			return s
		}
		s.Phase = common.PhaseThinking
		s.HasError = false
		s.Error = ""
		s.HasErrorNodeID = false
		s.ErrorNodeID = ""
		s.ErrorKind = nil
		s.Aborted = false
		s.StreamingText = ""
		s.ThinkingText = ""
		s.PendingToolCalls = nil
		s.Executing = nil
		return s

	// ── streaming ──
	case action.LlmStartedAction:
		if s.Phase != common.PhaseThinking {
			return s
		}
		s.StreamSeq++
		s.StreamingText = ""
		s.ThinkingText = ""
		return s

	case action.LlmDeltaAction:
		if s.Phase != common.PhaseThinking {
			return s
		}
		s.StreamingText += act.Delta
		return s

	case action.LlmThinkingAction:
		if s.Phase != common.PhaseThinking {
			return s
		}
		s.ThinkingText += act.Delta
		return s

	case action.LlmDoneAction:
		return transitionLlmDone(s, act.Data, now)

	case action.LlmFailedAction:
		return transitionLlmFailed(s, act.Data, now)

	case action.LlmGiveupAction:
		return transitionLlmGiveup(s, act.Data, now)

	// ── tools ──
	case action.ToolCallAction:
		// llm.done's transition already pushed the phase to calling-tools, so
		// idle can NOT be required here. A tool.call at idle is stale: ignore.
		if s.Phase == common.PhaseIdle {
			return s
		}
		s.Phase = common.PhaseCallingTools
		s.PendingToolCalls = append([]message.ToolCall(nil), act.Calls...)
		return s

	case action.ToolStartAction:
		// Unowned tool call rejection: an id not in the current batch (host
		// timing disorder / stale message) opens no execution ledger —
		// otherwise idle would keep a running tool and the two books would
		// disagree.
		matched := false
		for _, pending := range s.PendingToolCalls {
			if pending.ID == act.Call.ID {
				matched = true
				break
			}
		}
		if !matched {
			return s
		}
		tree, node := trace.Append(
			s.Trace, s.Trace.TipID, trace.KindToolCall, trace.StatusPending,
			act.Call.Name+" "+act.Call.Arguments, now,
			trace.WithDetail(act.Call.Arguments),
			trace.WithMeta([]trace.MetaPair{{Key: "tool", Value: act.Call.Name}}),
		)
		s.Trace = tree
		if s.OpenToolNodeIDs == nil {
			s.OpenToolNodeIDs = map[string]string{}
		} else {
			s.OpenToolNodeIDs = cloneStringMap(s.OpenToolNodeIDs)
		}
		s.OpenToolNodeIDs[act.Call.ID] = node.ID
		s.Executing = append(append([]state.ExecutingTool(nil), s.Executing...),
			state.ExecutingTool{Call: act.Call, StartedAt: now})
		return s

	case action.ToolProgressAction:
		// Progress for a tool that isn't running is dropped: stale message.
		if _, ok := s.OpenToolNodeIDs[act.Data.ToolCallID]; !ok {
			return s
		}
		if s.ToolProgress == nil {
			s.ToolProgress = map[string]state.ToolProgress{}
		} else {
			s.ToolProgress = cloneProgressMap(s.ToolProgress)
		}
		s.ToolProgress[act.Data.ToolCallID] = state.ToolProgress{
			ToolCallID: act.Data.ToolCallID,
			Content:    act.Data.Content,
		}
		return s

	case action.ToolResultAction:
		return transitionToolResult(s, act.Result, now)

	case action.ToolBatchDoneAction:
		return transitionToolBatchDone(s, act.Count, now)

	// ── persistence cursor ──
	case action.SessionPersistedAction:
		if act.UpToSeq > s.PersistedSeq {
			s.PersistedSeq = act.UpToSeq
		}
		return s

	// ── session restore ──
	case action.SessionRestoredAction:
		return transitionSessionRestored(s, act.Data, now)

	// ── tool set change ──
	case action.ToolsChangedAction:
		toolNames := make([]string, 0, len(act.Tools))
		for _, tool := range act.Tools {
			toolNames = append(toolNames, tool.Name)
		}
		// Old states (no head_tools yet) keep the PRE-change batch as head on
		// first change; otherwise the head would follow the new tool set and
		// the prefix would invalidate instantly.
		headTools := s.Prompt.HeadTools
		hasHead := s.Prompt.HasHeadTools
		if !hasHead {
			headTools = s.Prompt.Tools
			hasHead = true
		}
		s.Prompt.Tools = act.Tools
		s.Prompt.HeadTools = headTools
		s.Prompt.HasHeadTools = hasHead
		s.ToolNames = toolNames
		return s

	// ── session ──
	case action.ConversationResetAction:
		sessionID := s.Trace.SessionID
		if act.Data.HasSessionID {
			sessionID = act.Data.SessionID
		}
		sessionPath := s.SessionPath
		if act.Data.HasSessionPath {
			sessionPath = act.Data.SessionPath
		}
		toolNames := make([]string, 0, len(s.Prompt.Tools))
		for _, tool := range s.Prompt.Tools {
			toolNames = append(toolNames, tool.Name)
		}
		fresh := state.CreateInitialState(state.InitialStateOptions{
			SystemPrompt:   s.Prompt.SystemPrompt,
			ProviderName:   s.Model.Provider,
			ModelID:        s.Model.ModelID,
			ThinkingLevel:  s.Model.ThinkingLevel,
			ToolNames:      toolNames,
			MaxTurns:       s.MaxTurns,
			MaxLlmAttempts: s.MaxLlmAttempts,
			LlmTimeoutMs:   s.LlmTimeoutMs,
			SessionID:      sessionID,
			Cwd:            s.Cwd,
			SessionPath:    sessionPath,
		})
		// Keep the two loaded blocks (session-scoped, not conversation-scoped).
		fresh.Prompt = s.Prompt
		fresh.Model = s.Model
		fresh.CompactSettings = s.CompactSettings
		fresh.PersistedSeq = s.PersistedSeq
		return fresh

	// ── compaction ──
	case action.CompactRequestAction:
		return transitionCompactRequest(s, act.Reason, now)

	case action.CompactDoneAction:
		return transitionCompactDone(s, act.Data, now)

	case action.CompactFailedAction:
		return transitionCompactFailed(s, act.Data, now)

	case action.CompactSettingsChangedAction:
		s.CompactSettings = act.Settings
		return s

	// ── UI events ──
	//
	// Only state.ui changes: no tree nodes, no counters, no phase — that IS
	// the implementation of "not traced": the persister writes by tree, and
	// what's absent from the tree can't be written.
	case action.UiAction:
		return transitionUi(s, act.Event)
	}
	return s
}

func turnEndReasonFromStop(s state.AgentState) common.TurnEndReason {
	if s.StopReason != nil {
		switch *s.StopReason {
		case common.StopCompleted:
			return common.TurnCompleted
		case common.StopAborted:
			return common.TurnAborted
		}
	}
	if s.Aborted {
		return common.TurnAborted
	}
	return common.TurnError
}

func cloneStringMap(m map[string]string) map[string]string {
	out := make(map[string]string, len(m)+1)
	for k, v := range m {
		out[k] = v
	}
	return out
}

func cloneProgressMap(m map[string]state.ToolProgress) map[string]state.ToolProgress {
	out := make(map[string]state.ToolProgress, len(m)+1)
	for k, v := range m {
		out[k] = v
	}
	return out
}
